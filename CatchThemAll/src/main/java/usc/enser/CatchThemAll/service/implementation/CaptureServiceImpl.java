package usc.enser.CatchThemAll.service.implementation;

import com.example.grpc.*;
import com.google.common.util.concurrent.FutureCallback;
import io.github.resilience4j.circuitbreaker.annotation.CircuitBreaker;
import io.grpc.StatusException;
import io.grpc.StatusRuntimeException;
import org.jspecify.annotations.NonNull;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.cache.annotation.CacheEvict;
import org.springframework.cache.annotation.Cacheable;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.multipart.MultipartFile;

import com.google.common.util.concurrent.Futures;
import com.google.common.util.concurrent.ListenableFuture;
import com.google.protobuf.ByteString;

import java.io.IOException;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.Executor;
import java.util.concurrent.TimeUnit;

import usc.enser.CatchThemAll.config.CircuitBreakerConfig;
import usc.enser.CatchThemAll.exception.ApiException;
import usc.enser.CatchThemAll.exception.RecognitionServiceUnavailableException;
import usc.enser.CatchThemAll.persistence.entities.Captures;
import usc.enser.CatchThemAll.persistence.entities.Famous;
import usc.enser.CatchThemAll.persistence.entities.User;
import usc.enser.CatchThemAll.persistence.repositories.CaptureRepository;
import usc.enser.CatchThemAll.persistence.repositories.FamousRepository;
import usc.enser.CatchThemAll.persistence.repositories.UserRepository;
import usc.enser.CatchThemAll.presentation.dto.CaptureResponse;
import usc.enser.CatchThemAll.service.interfaces.ICaptureService;
import usc.enser.CatchThemAll.service.interfaces.IScoreService;

@Service
public class CaptureServiceImpl implements ICaptureService {

    private static final Logger log = LoggerFactory.getLogger(CaptureServiceImpl.class);

    private final CaptureServiceGrpc.CaptureServiceFutureStub captureServiceStub;
    private final IScoreService scoreService;
    private final CaptureRepository captureRepository;
    private final FamousRepository famousRepository;
    private final UserRepository userRepository;
    private final Executor executor;

    public CaptureServiceImpl(IScoreService scoreService, CaptureRepository captureRepository,
                              FamousRepository famousRepository,
                              UserRepository userRepository,
                              CaptureServiceGrpc.CaptureServiceFutureStub captureServiceStub,
                              Executor grpcExecutor) {
        this.scoreService = scoreService;
        this.captureRepository = captureRepository;
        this.famousRepository = famousRepository;
        this.userRepository = userRepository;
        this.captureServiceStub = captureServiceStub;
        this.executor = grpcExecutor;
    }

    @Override
    @CircuitBreaker(name = "facialRecognition", fallbackMethod = "recognitionFallback")
    public CompletableFuture<CaptureResponse> identify(UUID userId, MultipartFile image,
                                                       String name) throws IOException {

        User user = userRepository.findById(userId)
                .orElseThrow(() -> new ApiException(HttpStatus.NOT_FOUND, "user not found"));

        Famous famous = famousRepository.findByName(name.trim())
                .orElseThrow(() -> new ApiException(HttpStatus.NOT_FOUND, "famous not found"));

        CaptureIdentifyRequest identifyRequest = CaptureIdentifyRequest.newBuilder()
                .setImage(ByteString.copyFrom(image.getBytes()))
                .setName(famous.getName())
                .build();

        // Sin deadline, un cuelgue del servicio Python deja la petición (y el
        // circuit breaker) colgados para siempre: DEADLINE_EXCEEDED se mapea
        // a `504` en el handler.
        ListenableFuture<CaptureIdentifyResponse> futureResponse =
                captureServiceStub.withDeadlineAfter(60, TimeUnit.SECONDS).identify(identifyRequest);

        CompletableFuture<CaptureResponse> result = new CompletableFuture<>();

        Futures.addCallback(futureResponse, new FutureCallback<>() {
            @Override
            public void onSuccess(CaptureIdentifyResponse response) {
                try {
                    if (response == null) {
                        throw new IllegalStateException(
                                "No se pudo completar la identificación");
                    }

                    double similarity = response.getSimilarity();

                    // Preparamos la captura, pero todavía no la guardamos:
                    // `finishFuture` decide si es primera (persiste y puntúa) o
                    // repetida (no inserta otra fila).
                    Captures capture = newCapture(user, famous, similarity);

                    // Se le pasa el nombre canónico del famoso (el de la BD)
                    // para que espacios extra en el parte `name` no anulen el
                    // puntaje. Para una repetición la respuesta sale del objeto
                    // sin guardar: `toHistoryResponse` calcula `captured`
                    // contra la BD y ya sale `true`.
                    scoreService.finishFuture(famous.getName(), similarity, userId, capture);

                    result.complete(toHistoryResponse(capture));

                } catch (Exception e) {
                    result.completeExceptionally(e);
                }
            }

            @Override
            public void onFailure(@NonNull Throwable t) {
                result.completeExceptionally(t);
            }
            // El callback persiste con JPA: no puede correr en el hilo de
            // transporte de gRPC (bloquearía el canal), sino en el pool acotado.
        }, executor);

        return result;
    }

    public CompletableFuture<CaptureCreationResponse> create(MultipartFile image, String name) throws IOException{
        if (image == null || image.isEmpty()) {
            throw new ApiException(HttpStatus.BAD_REQUEST, "image is required");
        }

        byte[] bytes = image.getBytes();

        CaptureCreationRequest creationRequest = CaptureCreationRequest.newBuilder()
                .setImage(ByteString.copyFrom(bytes))
                .setName(name)
                .build();

        ListenableFuture<CaptureCreationResponse> futureResponse =
                captureServiceStub.withDeadlineAfter(60, TimeUnit.SECONDS).create(creationRequest);

        CompletableFuture<CaptureCreationResponse> result = new CompletableFuture<>();

        Futures.addCallback(futureResponse, new FutureCallback<CaptureCreationResponse>() {
            @Override
            public void onSuccess(CaptureCreationResponse r) {
                result.complete(r);
            }

            @Override
            public void onFailure(Throwable t) {
                result.completeExceptionally(t);
            }
        }, executor);

        return result;
    }

    @Override
    @Transactional(readOnly = true)
    @Cacheable(cacheNames = "captures", key = "#userId", unless = "#result == null")
    public List<CaptureResponse> findMine(UUID userId) {
        User user = getUserOrThrow(userId);
        return captureRepository.findAllByUserOrderByTimestampDesc(user).stream()
                .map(this::toHistoryResponse)
                .toList();
    }

    @Override
    @Transactional(readOnly = true)
    public CaptureResponse findMineById(UUID userId, UUID captureId) {
        User user = getUserOrThrow(userId);
        Captures capture = captureRepository.findByCaptureIdAndUser(captureId, user)
                .orElseThrow(() -> new ApiException(HttpStatus.NOT_FOUND, "capture not found"));
        return toHistoryResponse(capture);
    }

    private CompletableFuture<CaptureResponse> recognitionFallback(UUID userId, MultipartFile image,
                                                                    String name, Throwable exception) {
        // Los errores de negocio (usuario o famoso inexistentes, foto sin cara,
        // imagen demasiado grande, ...) no significan que el reconocimiento
        // esté caído: se reproponen tal cual para que cada uno conserve su
        // código HTTP (404/400/413/422). Solo la indisponibilidad real del
        // microservicio se convierte en 503.
        Throwable businessError = findBusinessError(exception);
        if (businessError != null) {
            return CompletableFuture.failedFuture(businessError);
        }

        log.warn("Reconocimiento facial no disponible: {}", exception.getMessage(), exception);

        return CompletableFuture.failedFuture(
                new RecognitionServiceUnavailableException(
                        "Facial recognition service unavailable", exception
                )
        );
    }

    private static Throwable findBusinessError(Throwable exception) {
        Throwable cause = exception;
        while (cause != null) {
            if (cause instanceof ApiException apiException) {
                return apiException;
            }
            if (cause instanceof StatusRuntimeException statusRuntimeException
                    && CircuitBreakerConfig.isBusinessStatus(statusRuntimeException.getStatus().getCode())) {
                return statusRuntimeException;
            }
            if (cause instanceof StatusException statusException
                    && CircuitBreakerConfig.isBusinessStatus(statusException.getStatus().getCode())) {
                return statusException;
            }
            cause = cause.getCause();
        }
        return null;
    }

    /**
     * Captura nueva sin persistir. La aceptación de la foto la decide el
     * servicio de reconocimiento (umbral 0.7 en Python, ver proto/capture.proto);
     * Java no filtra por similitud: persiste lo que el servicio acepta.
     */
    private Captures newCapture(User user, Famous famous, double similarity) {
        Captures capture = new Captures();
        capture.setUser(user);
        capture.setFamous(famous);
        capture.setTimestamp(Timestamp.from(Instant.now()));
        capture.setSimilarity(similarity);

        return capture;
    }

    private CaptureResponse toHistoryResponse(Captures capture) {
        Double similarity = capture.getSimilarity();
        boolean repeated = capture.getTimestamp() != null &&
                captureRepository.existsByFamousAndUserAndTimestampBefore(
                        capture.getFamous(), capture.getUser(), capture.getTimestamp());
        return new CaptureResponse(
                capture.getCaptureId(),
                capture.getFamous().getFamousId(),
                capture.getFamous().getName(),
                similarity == null ? 0.0 : similarity,
                repeated,
                capture.getTimestamp());
    }

    private User getUserOrThrow(UUID userId) {
        return userRepository.findById(userId)
                .orElseThrow(() -> new ApiException(HttpStatus.NOT_FOUND, "user not found"));
    }
}
