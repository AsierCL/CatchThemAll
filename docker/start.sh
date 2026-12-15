#!/usr/bin/env bash
# Arranca el servicio facial (gRPC interno en localhost:9090) y la API Spring Boot
# (puerto $PORT). Si cualquiera de los dos termina, se detiene todo para que la
# plataforma reinicie el contenedor.
set -Eeuo pipefail

export FACIAL_PORT="${FACIAL_PORT:-9090}"

python -m capture_service.server &
FACIAL_PID=$!
java -jar /app/app.jar &
JAVA_PID=$!

shutdown() {
  kill -TERM "$FACIAL_PID" "$JAVA_PID" 2>/dev/null || true
  wait 2>/dev/null || true
}
trap shutdown TERM INT

wait -n "$FACIAL_PID" "$JAVA_PID" || true
kill -TERM "$FACIAL_PID" "$JAVA_PID" 2>/dev/null || true
wait 2>/dev/null || true
