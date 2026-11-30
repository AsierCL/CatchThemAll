package usc.enser.CatchThemAll.config;

import io.github.resilience4j.common.circuitbreaker.configuration.CircuitBreakerConfigCustomizer;
import io.grpc.Status;
import io.grpc.StatusException;
import io.grpc.StatusRuntimeException;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

import java.util.Set;

import usc.enser.CatchThemAll.exception.ApiException;

@Configuration
public class CircuitBreakerConfig {

    /**
     * Estados que describen un resultado de negocio de la peticion (la foto no
     * coincide, no tiene cara, es demasiado grande, ...) y no una indisponibilidad
     * del servicio de reconocimiento. No deben contar como fallos del circuito:
     * con ellos contando, un uso normal (gente fotografiando cosas sin match)
     * abriria el circuito.
     */
    private static final Set<Status.Code> BUSINESS_STATUSES = Set.of(
            Status.Code.NOT_FOUND,
            Status.Code.INVALID_ARGUMENT,
            Status.Code.FAILED_PRECONDITION,
            Status.Code.ALREADY_EXISTS,
            Status.Code.OUT_OF_RANGE,
            Status.Code.RESOURCE_EXHAUSTED,
            Status.Code.PERMISSION_DENIED
    );

    public static boolean isBusinessStatus(Status.Code code) {
        return BUSINESS_STATUSES.contains(code);
    }

    @Bean
    public CircuitBreakerConfigCustomizer facialRecognitionCustomizer() {
        return CircuitBreakerConfigCustomizer
                .of("facialRecognition", builder -> builder
                        .recordException(exception -> {
                            Throwable cause = exception;

                            while (cause != null) {
                                if (cause instanceof StatusRuntimeException || cause instanceof StatusException) {
                                    return true;
                                }

                                cause = cause.getCause();
                            }

                            return false;
                        })
                        // Los errores de negocio (ApiException del propio servicio o
                        // estados gRPC que describen la foto, no la salud del
                        // microservicio) no cuentan como fallos.
                        .ignoreException(exception -> {
                            Throwable cause = exception;

                            while (cause != null) {
                                if (cause instanceof ApiException) {
                                    return true;
                                }
                                if (cause instanceof StatusRuntimeException statusRuntimeException) {
                                    return isBusinessStatus(statusRuntimeException.getStatus().getCode());
                                }
                                if (cause instanceof StatusException statusException) {
                                    return isBusinessStatus(statusException.getStatus().getCode());
                                }

                                cause = cause.getCause();
                            }

                            return false;
                        })
                );
    }
}
