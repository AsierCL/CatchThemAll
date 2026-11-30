package usc.enser.CatchThemAll.aspect;

import com.github.benmanes.caffeine.cache.Cache;
import com.github.benmanes.caffeine.cache.Caffeine;
import io.github.bucket4j.Bandwidth;
import io.github.bucket4j.Bucket;
import io.github.bucket4j.ConsumptionProbe;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Component;
import org.springframework.web.method.HandlerMethod;
import org.springframework.web.servlet.HandlerInterceptor;
import usc.enser.CatchThemAll.annotations.RateLimited;
import usc.enser.CatchThemAll.exception.ApiException;

import java.security.Principal;
import java.time.Duration;
import java.util.concurrent.TimeUnit;

@Component
public class RateLimitingInterceptor implements HandlerInterceptor {

    private final Cache<String, Bucket> cache = Caffeine.newBuilder()
            .maximumSize(50_000)
            .expireAfterAccess(Duration.ofHours(1))
            .build();

    @Override
    public boolean preHandle(HttpServletRequest request, HttpServletResponse response, Object handler) {
        if (!(handler instanceof HandlerMethod handlerMethod)) {
            return true;
        }

        RateLimited config = handlerMethod.getMethodAnnotation(RateLimited.class);
        if (config == null) {
            config = handlerMethod.getBeanType().getAnnotation(RateLimited.class);
        }
        if (config == null) {
            return true; // Endpoint sin límite específico
        }
        final RateLimited limits = config;

        // Clave combinando cliente + método destino.
        String key = clientKey(request) + ":" + handlerMethod.getMethod().toGenericString();
        Bucket bucket = cache.get(key, k -> Bucket.builder()
                .addLimit(Bandwidth.builder()
                        .capacity(limits.capacity())
                        .refillGreedy(limits.capacity(), Duration.of(limits.duration(), limits.unit()))
                        .build())
                .build());

        ConsumptionProbe probe = bucket.tryConsumeAndReturnRemaining(1);
        if (probe.isConsumed()) {
            response.addHeader("X-Rate-Limit-Remaining", String.valueOf(probe.getRemainingTokens()));
            return true;
        }

        long waitSeconds = Math.max(1, TimeUnit.NANOSECONDS.toSeconds(probe.getNanosToWaitForRefill()));
        response.addHeader("Retry-After", String.valueOf(waitSeconds));
        throw new ApiException(HttpStatus.TOO_MANY_REQUESTS, "Demasiadas peticiones a este recurso");
    }

    /**
     * Identifica al cliente del cubo. Preferencia:
     * 1. Usuario autenticado (el `sub` del JWT): cada cuenta tiene su propio
     *    cubo, y un atacante que rote IPs no agrava a otros usuarios.
     * 2. `X-Forwarded-For` (primer valor) cuando la petición llega tras un
     *    reverse proxy o NAT: usar la IP de transporte agruparía a todos los
     *    usuarios del proxy en un solo cubo.
     * 3. IP de transporte para conexiones directas.
     */
    private String clientKey(HttpServletRequest request) {
        Principal principal = request.getUserPrincipal();
        if (principal != null && principal.getName() != null && !principal.getName().isBlank()) {
            return "user:" + principal.getName();
        }
        String forwarded = request.getHeader("X-Forwarded-For");
        if (forwarded != null && !forwarded.isBlank()) {
            return "ip:" + forwarded.split(",")[0].trim();
        }
        return "ip:" + request.getRemoteAddr();
    }
}
