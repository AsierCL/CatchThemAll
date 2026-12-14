#!/usr/bin/env bash
#
# Levanta el stack de desarrollo de CatchThemAll:
#   1. Microservicio Python de reconocimiento facial (gRPC)
#   2. API Spring Boot (Maven)
#   3. Carga de embeddings de private/famosos si hace falta (las fotos que
#      fallan no tumban el stack: se acumulan, se resumen al final y la
#      próxima ejecución las reintenta)
#   4. Frontend Vite
#
# La persistencia vive en Supabase por defecto; apuntando las variables
# SUPABASE_DB_* al Postgres local de CatchThemAll/docker-compose.yaml (ver
# README.md, "Base local con Docker") se puede probar todo en local.
# Las credenciales se leen de FacialRecognition/.env si existe (las variables ya
# exportadas en el entorno tienen prioridad). FacialRecognition/.env.example
# documenta las variables necesarias.
#
# API y frontend escuchan en 0.0.0.0 para poder abrirlos desde el teléfono u
# otra máquina de la red local.
#
# Uso:
#   ./run.sh
#
# Variables opcionales:
#   BIND_HOST=0.0.0.0
#   BACKEND_PORT=8080
#   FRONTEND_PORT=5173
#   FACIAL_PORT=9090        (puerto gRPC del servicio de reconocimiento)
#   FACIAL_GRPC_PORT       (puerto gRPC al que conecta la API; por defecto,
#                           el mismo FACIAL_PORT)
#   VITE_API_PROXY_TARGET=http://127.0.0.1:8080
#
# Ctrl+C detiene API, frontend y reconocimiento facial.

set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BACKEND_DIR="$ROOT_DIR/CatchThemAll"
FRONTEND_DIR="$ROOT_DIR/Frontend"
FACIAL_DIR="$ROOT_DIR/FacialRecognition"
FACIAL_VENV="$FACIAL_DIR/.venv"
ENV_FILE="$FACIAL_DIR/.env"
FAMOUS_DIR="$ROOT_DIR/private/famosos"
RUN_DIR="$ROOT_DIR/.run"
BACKEND_LOG="$RUN_DIR/backend.log"
FRONTEND_LOG="$RUN_DIR/frontend.log"
FACIAL_LOG="$RUN_DIR/facial.log"

BIND_HOST="${BIND_HOST:-0.0.0.0}"
BACKEND_PORT="${BACKEND_PORT:-8080}"
FRONTEND_PORT="${FRONTEND_PORT:-5173}"
FACIAL_PORT="${FACIAL_PORT:-9090}"
# La API conecta con el servicio facial por gRPC: FACIAL_GRPC_PORT alimenta el
# placeholder ${FACIAL_GRPC_PORT:9090} de application.properties y por defecto
# es el mismo FACIAL_PORT (así mover uno solo mueve todo el circuito gRPC).
export FACIAL_GRPC_PORT="${FACIAL_GRPC_PORT:-${FACIAL_PORT}}"
export VITE_API_PROXY_TARGET="${VITE_API_PROXY_TARGET:-http://127.0.0.1:${BACKEND_PORT}}"

BACKEND_PID=""
FRONTEND_PID=""
FACIAL_PID=""
CLEANED=0
FACIAL_STARTED=0

if [[ -t 1 ]]; then
  BOLD=$'\033[1m'
  RED=$'\033[31m'
  DIM=$'\033[2m'
  RESET=$'\033[0m'
else
  BOLD=""
  RED=""
  DIM=""
  RESET=""
fi

log() { printf '%s[run]%s %s\n' "${BOLD}${RED}" "$RESET" "$*"; }
note() { printf '%s[run]%s %s\n' "$DIM" "$RESET" "$*"; }
fail() {
  printf '\n%s[run] Error:%s %s\n' "${BOLD}${RED}" "$RESET" "$*" >&2
  exit 1
}

need() {
  command -v "$1" >/dev/null 2>&1 || fail "Falta '$1'. Instalalo y volvé a intentarlo."
}

port_in_use() {
  local port="$1"
  (exec 3<>"/dev/tcp/127.0.0.1/${port}") >/dev/null 2>&1
}

stop_group() {
  local pid="$1"
  [[ -z "$pid" ]] && return 0

  if kill -0 -- "-${pid}" 2>/dev/null; then
    kill -TERM -- "-${pid}" 2>/dev/null || true
  elif kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
}

cleanup() {
  local status=$?
  [[ "$CLEANED" -eq 1 ]] && return
  CLEANED=1
  trap - EXIT INT TERM HUP

  if [[ -n "$BACKEND_PID" || -n "$FRONTEND_PID" || -n "$FACIAL_PID" ]]; then
    log "Deteniendo API, frontend y reconocimiento facial..."
    stop_group "$BACKEND_PID"
    stop_group "$FRONTEND_PID"
    stop_group "$FACIAL_PID"

    # Da un margen para el cierre ordenado y después fuerza el grupo completo.
    for _ in {1..10}; do
      if { [[ -z "$BACKEND_PID" ]] || ! kill -0 "$BACKEND_PID" 2>/dev/null; } &&
        { [[ -z "$FRONTEND_PID" ]] || ! kill -0 "$FRONTEND_PID" 2>/dev/null; } &&
        { [[ -z "$FACIAL_PID" ]] || ! kill -0 "$FACIAL_PID" 2>/dev/null; }; then
        break
      fi
      sleep 0.3
    done

    [[ -n "$BACKEND_PID" ]] && kill -KILL -- "-${BACKEND_PID}" 2>/dev/null || true
    [[ -n "$FRONTEND_PID" ]] && kill -KILL -- "-${FRONTEND_PID}" 2>/dev/null || true
    [[ -n "$FACIAL_PID" ]] && kill -KILL -- "-${FACIAL_PID}" 2>/dev/null || true
    wait 2>/dev/null || true
  fi

  exit "$status"
}
trap cleanup EXIT INT TERM HUP

wait_for_http() {
  local name="$1"
  local url="$2"
  local pid="$3"
  local max_seconds="$4"
  local log_file="$5"

  for ((i = 0; i < max_seconds; i++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      printf '\n--- últimas líneas de %s ---\n' "$log_file" >&2
      tail -n 80 "$log_file" >&2 || true
      fail "$name terminó antes de estar listo."
    fi
    if curl -fsS --max-time 2 "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done

  printf '\n--- últimas líneas de %s ---\n' "$log_file" >&2
  tail -n 80 "$log_file" >&2 || true
  fail "$name no respondió en ${max_seconds}s."
}

wait_for_tcp() {
  local name="$1"
  local port="$2"
  local pid="$3"
  local max_seconds="$4"
  local log_file="$5"

  for ((i = 0; i < max_seconds; i++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      printf '\n--- últimas líneas de %s ---\n' "$log_file" >&2
      tail -n 80 "$log_file" >&2 || true
      fail "$name terminó antes de estar listo."
    fi
    if port_in_use "$port"; then
      return 0
    fi
    sleep 1
  done

  printf '\n--- últimas líneas de %s ---\n' "$log_file" >&2
  tail -n 80 "$log_file" >&2 || true
  fail "$name no escuchó en el puerto ${port} en ${max_seconds}s."
}

# Healthcheck real del reconocimiento facial: usa el venv de Python y el
# healthcheck gRPC estándar (grpcio-health-checking, en requirements.txt).
# Devuelve 0 solo si el servidor responde SERVING para el servicio "" (el
# estado global del servidor); cualquier error de conexión o de RPC cuenta
# como "no saludable" y no imprime nada (el que llama decide el mensaje).
facial_health() {
  FACIAL_PORT="${FACIAL_PORT}" "$FACIAL_VENV/bin/python" -c '
import os
import sys

import grpc
from grpc_health.v1 import health_pb2, health_pb2_grpc

try:
    channel = grpc.insecure_channel("localhost:" + os.environ["FACIAL_PORT"])
    try:
        response = health_pb2_grpc.HealthStub(channel).Check(
            health_pb2.HealthCheckRequest(service=""), timeout=5
        )
    finally:
        channel.close()
    healthy = response.status == health_pb2.HealthCheckResponse.SERVING
except Exception:
    healthy = False
sys.exit(0 if healthy else 1)
'
}

# Espera a que el reconocimiento facial recién arrancado pase el healthcheck
# (el puerto TCP abierto no garantiza que el servicio gRPC esté listo).
wait_for_facial_health() {
  local pid="$1"
  local max_seconds="$2"
  local log_file="$3"
  local i

  for ((i = 0; i < max_seconds; i++)); do
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
      printf '\n--- últimas líneas de %s ---\n' "$log_file" >&2
      tail -n 80 "$log_file" >&2 || true
      fail "El reconocimiento facial terminó antes de pasar el healthcheck."
    fi
    if facial_health; then
      return 0
    fi
    sleep 1
  done

  printf '\n--- últimas líneas de %s ---\n' "$log_file" >&2
  tail -n 80 "$log_file" >&2 || true
  fail "El reconocimiento facial no respondió SERVING al healthcheck en ${max_seconds}s."
}

detect_lan_ip() {
  if command -v ip >/dev/null 2>&1; then
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}'
    return
  fi
  if command -v hostname >/dev/null 2>&1 && hostname -I >/dev/null 2>&1; then
    hostname -I 2>/dev/null | awk '{print $1; exit}'
    return
  fi
  if command -v ipconfig >/dev/null 2>&1; then
    ipconfig getifaddr en0 2>/dev/null || true
  fi
}

# Carga las credenciales de Supabase desde FacialRecognition/.env. Las
# variables que ya estén en el entorno real tienen prioridad (mismo
# comportamiento que python-dotenv en el servicio de reconocimiento).
load_env_file() {
  [[ -f "$ENV_FILE" ]] || return 0
  local line key value
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" == \#* || "$line" != *=* ]] && continue
    key="${line%%=*}"
    value="${line#*=}"
    # Quita comillas envolventes (simples o dobles).
    if [[ "$value" == \"*\" ]]; then value="${value#\"}"; value="${value%\"}"
    elif [[ "$value" == \'*\' ]]; then value="${value#\'}"; value="${value%\'}"; fi
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    [[ -n "${!key:-}" ]] && continue
    export "$key=$value"
  done < "$ENV_FILE"
}

check_supabase_env() {
  local -a missing=()
  local var
  for var in SUPABASE_DB_HOST SUPABASE_DB_PORT SUPABASE_DB_NAME SUPABASE_DB_USER SUPABASE_DB_PASSWORD; do
    [[ -z "${!var:-}" ]] && missing+=("$var")
  done
  if ((${#missing[@]} > 0)); then
    fail "Faltan las variables ${missing[*]}. Definilas en el entorno o en ${ENV_FILE} (ver FacialRecognition/.env.example)."
  fi
}

# Ejecuta SQL contra la misma base Supabase que usan la API y el servicio de
# reconocimiento. Requiere el venv de Python (psycopg2); el SQL llega como
# primer argumento y el resto como parámetros posicionales (%s en el SQL).
db_sql() {
  local sql="$1"
  shift
  (
    cd "$FACIAL_DIR" &&
    "$FACIAL_VENV/bin/python" - "$sql" "$@" <<'PY'
import os
import sys

import psycopg2

sql = sys.argv[1]
params = sys.argv[2:]

try:
    connection = psycopg2.connect(
        host=os.environ["SUPABASE_DB_HOST"],
        port=os.environ["SUPABASE_DB_PORT"],
        dbname=os.environ["SUPABASE_DB_NAME"],
        user=os.environ["SUPABASE_DB_USER"],
        password=os.environ["SUPABASE_DB_PASSWORD"],
        sslmode=os.environ.get("SUPABASE_DB_SSLMODE", "require"),
        connect_timeout=10,
    )
except psycopg2.Error as error:
    print(f"No se pudo conectar con Supabase: {error}", file=sys.stderr)
    sys.exit(1)

try:
    try:
        with connection.cursor() as cursor:
            cursor.execute(sql, params)
            if cursor.description is not None:
                for row in cursor.fetchall():
                    print("\t".join("" if value is None else str(value) for value in row))
        connection.commit()
    except psycopg2.Error as error:
        print(f"La consulta contra Supabase falló: {error}", file=sys.stderr)
        sys.exit(1)
finally:
    connection.close()
PY
  )
}

ensure_facial_venv() {
  if [[ ! -x "$FACIAL_VENV/bin/python" ]]; then
    log "Creando entorno Python del reconocimiento facial..."
    python3 -m venv "$FACIAL_VENV" || fail "No se pudo crear el venv en ${FACIAL_VENV}."
  fi

  local requirements_hash marker
  requirements_hash="$(sha256sum "$FACIAL_DIR/requirements.txt" | awk '{print $1}')"
  marker="$FACIAL_VENV/.requirements.sha256"

  if [[ ! -f "$marker" || "$(cat "$marker")" != "$requirements_hash" ]]; then
    log "Instalando dependencias del reconocimiento facial (la primera vez puede tardar)..."
    if ! "$FACIAL_VENV/bin/python" -m pip install --disable-pip-version-check \
      -r "$FACIAL_DIR/requirements.txt" >"$RUN_DIR/facial-install.log" 2>&1; then
      tail -n 80 "$RUN_DIR/facial-install.log" >&2 || true
      fail "No se pudieron instalar las dependencias del reconocimiento facial."
    fi
    printf '%s\n' "$requirements_hash" >"$marker"
  fi
}

start_facial_service() {
  if port_in_use "$FACIAL_PORT"; then
    note "El puerto ${FACIAL_PORT} ya está ocupado; verificando que el proceso existente sea el servicio facial y esté saludable..."
    # Un puerto abierto no basta: puede ser un binario viejo, con otro modelo
    # u otra base. Se le exige el healthcheck gRPC (unos pocos reintentos para
    # no fallar por una conexión todavía fría).
    local i healthy=0
    for ((i = 0; i < 5; i++)); do
      if facial_health; then
        healthy=1
        break
      fi
      sleep 1
    done
    if [[ "$healthy" -ne 1 ]]; then
      fail "El proceso que ya escucha en localhost:${FACIAL_PORT} no pasa el healthcheck gRPC del reconocimiento facial (se espera SERVING). Parece un proceso viejo o distinto: matalo vos (p. ej. pkill -f capture_service.server) y volvé a ejecutar ./run.sh, o usá FACIAL_PORT=otro puerto. No lo cierro desde acá porque no es un proceso que haya arrancado este script."
    fi
    note "El reconocimiento facial ya está escuchando y saludable en localhost:${FACIAL_PORT}; se reutiliza."
    FACIAL_STARTED=0
    return
  fi

  log "Arrancando reconocimiento facial en localhost:${FACIAL_PORT}..."
  set -m
  (
    cd "$FACIAL_DIR"
    export PYTHONPATH="$FACIAL_DIR/src"
    # server.py lee FACIAL_PORT para decidir dónde escuchar.
    export FACIAL_PORT
    exec "$FACIAL_VENV/bin/python" -m capture_service.server
  ) >"$FACIAL_LOG" 2>&1 &
  FACIAL_PID=$!
  set +m
  FACIAL_STARTED=1
}

embedding_count() {
  local name="$1"
  db_sql "SELECT count(*) FROM face_embeddings WHERE name = %s" "$name" 2>/dev/null | tr -d '[:space:]'
}

SEED_TOKEN=""
PHOTOS_LOADED=0
PHOTOS_FAILED=()

# La carga de muestras (`POST /captures/create`) exige autenticacion. run.sh usa
# una cuenta "seed" propia: la contraseña se genera una sola vez y queda en
# $RUN_DIR/seed-credentials (`.run/` esta ignorado por git).
# Devuelve 0 con token en mano o 1 si no se pudo autenticar/crear la cuenta;
# no mata el stack: decide el que llama (antes de empezar la carga es fatal,
# en el reintento de una foto solo cuenta como foto fallida).
seed_login() {
  local force="${1:-}"
  if [[ -n "$SEED_TOKEN" && "$force" != "force" ]]; then
    return 0
  fi
  SEED_TOKEN=""

  local creds password="" response
  creds="$RUN_DIR/seed-credentials"
  if [[ -f "$creds" ]]; then
    password="$(sed -n 's/^SEED_PASSWORD=//p' "$creds" | head -n 1)"
  fi
  if [[ -z "$password" ]]; then
    password="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    printf 'SEED_PASSWORD=%s\n' "$password" >"$creds"
    chmod 600 "$creds"
  fi

  log "Autenticando la cuenta seed para la carga de muestras..."
  if ! response="$(curl -sS --max-time 15 -X POST "http://127.0.0.1:${BACKEND_PORT}/auth/login" \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"seed\",\"password\":\"${password}\"}")"; then
    return 1
  fi
  SEED_TOKEN="$(printf '%s' "$response" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"

  if [[ -z "$SEED_TOKEN" ]]; then
    # Aun no existe: registrarla (y quedarse con su token).
    if ! response="$(curl -sS --max-time 15 -X POST "http://127.0.0.1:${BACKEND_PORT}/auth/register" \
      -H "Content-Type: application/json" \
      -d "{\"name\":\"seed\",\"password\":\"${password}\",\"email\":\"seed@catchthemall.local\",\"birthDate\":\"2000-01-01\"}")"; then
      return 1
    fi
    SEED_TOKEN="$(printf '%s' "$response" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
    if [[ -z "$SEED_TOKEN" ]]; then
      return 1
    fi
  fi
}

delete_embeddings() {
  local name="$1"
  db_sql "DELETE FROM face_embeddings WHERE name = %s" "$name" >/dev/null
}

ensure_famous() {
  local name="$1"
  local category="$2"
  local type="$3"

  db_sql \
    "INSERT INTO famous (famous_id, pokedex_number, name, category, type)
SELECT gen_random_uuid(),
       COALESCE((SELECT MAX(pokedex_number) FROM famous), 0) + 1,
       %s, %s, %s
WHERE NOT EXISTS (SELECT 1 FROM famous WHERE name = %s);

UPDATE famous
SET category = %s,
    type = %s
WHERE name = %s" \
    "$name" "$category" "$type" "$name" "$category" "$type" "$name" >/dev/null
}

# Sube una foto de un famoso a /captures/create. El token de acceso vive 15
# minutos: en cargas largas puede vencer a mitad de trabajo, así que si el
# primer intento falla se re-autentica y se reintenta esa foto una sola vez.
# Devuelve 0 si la foto quedó cargada y 1 si no (decidir si es fatal es
# asunto del que llama; una foto fallida nunca tumba el stack).
upload_famous_photo() {
  local photo="$1"
  local name="$2"

  if curl -fsS --max-time 60 -X POST "http://127.0.0.1:${BACKEND_PORT}/captures/create" \
    -H "Authorization: Bearer ${SEED_TOKEN}" \
    -F "image=@${photo}" --form-string "name=${name}" >/dev/null; then
    return 0
  fi
  seed_login force || return 1
  curl -fsS --max-time 60 -X POST "http://127.0.0.1:${BACKEND_PORT}/captures/create" \
    -H "Authorization: Bearer ${SEED_TOKEN}" \
    -F "image=@${photo}" --form-string "name=${name}" >/dev/null
}

load_famous_photos() {
  local dir="$1"
  local name category type
  name="$(basename "$dir")"
  category="Common"
  type="Meme"

  if [[ -f "$dir/.meta" ]]; then
    category="$(sed -n 's/^category=//p' "$dir/.meta" | head -n 1)"
    type="$(sed -n 's/^type=//p' "$dir/.meta" | head -n 1)"
    category="${category:-Common}"
    type="${type:-Meme}"
  fi

  local -a photos
  mapfile -t photos < <(
    find "$dir" -maxdepth 1 -type f \
      \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.webp' \) \
      -print | sort
  )

  # El famoso existe en el catalogo aunque todavia no tenga fotos.
  ensure_famous "$name" "$category" "$type"

  if ((${#photos[@]} == 0)); then
    note "Sin fotos en private/famosos/${name}; se omite la carga de embeddings."
    return
  fi

  local hash marker count
  hash="$(for photo in "${photos[@]}"; do sha256sum "$photo"; done | sha256sum | awk '{print $1}')"
  marker="$dir/.embeddings.sha256"
  count="$(embedding_count "$name" || true)"

  if [[ -f "$marker" && "$(cat "$marker")" == "$hash" && "${count:-0}" -gt 0 ]]; then
    note "Embeddings de ${name} al día (${count})."
    return
  fi

  log "Cargando ${#photos[@]} foto(s) de ${name}..."
  delete_embeddings "$name"
  # Sin cuenta seed no se puede cargar ninguna foto: eso sí es fatal (la API
  # está arriba pero no autentica), y se corta antes del bucle de fotos.
  seed_login || fail "No se pudo autenticar la cuenta seed para cargar fotos de ${name}. Revisá ${BACKEND_LOG}."

  local -a failed=()
  local photo
  for photo in "${photos[@]}"; do
    if upload_famous_photo "$photo" "$name"; then
      PHOTOS_LOADED=$((PHOTOS_LOADED + 1))
      note "  ✓ $(basename "$photo")"
    else
      # Una foto que falla (sin cara, ilegible, etc.) no tumba el stack: se
      # acumula y se sigue con el resto.
      failed+=("$(basename "$photo")")
      PHOTOS_FAILED+=("${name}/$(basename "$photo")")
      note "  ✗ $(basename "$photo") de ${name}"
    fi
  done

  count="$(embedding_count "$name" || true)"
  if ((${#failed[@]} > 0)); then
    log "Atención: ${#failed[@]} de ${#photos[@]} fotos de ${name} fallaron: ${failed[*]}."
    # Sin el marcador, la próxima ejecución reintenta todas las fotos de este
    # famoso (los embeddings que sí cargaron se reemplazan al reintentar).
    note "No se marca ${name} como cargado; la próxima ejecución lo reintenta."
  else
    # El marcador solo se escribe con la carga completa del famoso.
    printf '%s\n' "$hash" >"$marker"
  fi
  note "Embeddings de ${name}: ${count:-0} ($((${#photos[@]} - ${#failed[@]}))/${#photos[@]} fotos)."
}

seed_famous_embeddings() {
  mkdir -p "$FAMOUS_DIR"

  if [[ -z "$(db_sql "SELECT to_regclass('public.face_embeddings');" 2>/dev/null | tr -d '[:space:]')" ]]; then
    fail "El servicio facial no creó la tabla face_embeddings en Supabase. Revisá ${FACIAL_LOG}."
  fi

  local found=0 dir
  while IFS= read -r -d '' dir; do
    found=1
    load_famous_photos "$dir"
  done < <(find "$FAMOUS_DIR" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)

  if [[ "$found" -eq 0 ]]; then
    note "No hay carpetas en private/famosos; no se cargaron embeddings."
  fi
}

for cmd in java node npm curl python3; do
  need "$cmd"
done

[[ -x "$BACKEND_DIR/mvnw" ]] || fail "No encontré $BACKEND_DIR/mvnw."
[[ -d "$FACIAL_DIR" ]] || fail "No encontré $FACIAL_DIR."

if port_in_use "$BACKEND_PORT"; then
  fail "El puerto ${BACKEND_PORT} ya está en uso. Cerrá ese proceso o usá BACKEND_PORT=otro."
fi
if port_in_use "$FRONTEND_PORT"; then
  fail "El puerto ${FRONTEND_PORT} ya está en uso. Cerrá ese proceso o usá FRONTEND_PORT=otro."
fi

mkdir -p "$RUN_DIR"
: >"$BACKEND_LOG"
: >"$FRONTEND_LOG"
: >"$FACIAL_LOG"
: >"$RUN_DIR/facial-install.log"

if [[ ! -d "$FRONTEND_DIR/node_modules" ]]; then
  log "Instalando dependencias del frontend (primera vez)..."
  (cd "$FRONTEND_DIR" && npm ci)
fi

if [[ -f "$ENV_FILE" ]]; then
  log "Cargando credenciales de Supabase desde ${ENV_FILE}..."
fi
load_env_file
check_supabase_env
# La API espera una URL JDBC; si el entorno no trae una propia se arma con las
# mismas variables que usa el servicio de reconocimiento facial.
export SUPABASE_DB_URL="${SUPABASE_DB_URL:-jdbc:postgresql://${SUPABASE_DB_HOST}:${SUPABASE_DB_PORT}/${SUPABASE_DB_NAME}}"

# El venv se necesita para arrancar el servicio Y para verificar por healthcheck
# a un proceso que ya estuviera escuchando (además del SQL de la carga), así
# que se prepara siempre, también cuando el puerto está ocupado.
ensure_facial_venv
start_facial_service

log "Arrancando API en ${BIND_HOST}:${BACKEND_PORT}..."
# Job control: cada servicio queda en su propio grupo de procesos para poder
# detener también los procesos hijos (Java de Spring Boot, Vite bajo npm).
# La API toma las credenciales de Supabase del entorno (SUPABASE_DB_URL,
# SUPABASE_DB_USER y SUPABASE_DB_PASSWORD, cargadas más arriba) y el puerto
# gRPC del servicio facial de FACIAL_GRPC_PORT (exportado más arriba).
set -m
(
  cd "$BACKEND_DIR"
  exec ./mvnw -ntp spring-boot:run \
    -Dspring-boot.run.arguments="--server.address=${BIND_HOST} --server.port=${BACKEND_PORT}"
) >"$BACKEND_LOG" 2>&1 &
BACKEND_PID=$!

log "Arrancando frontend en ${BIND_HOST}:${FRONTEND_PORT}..."
(
  cd "$FRONTEND_DIR"
  exec npm run dev -- --host "$BIND_HOST" --port "$FRONTEND_PORT" --strictPort
) >"$FRONTEND_LOG" 2>&1 &
FRONTEND_PID=$!
set +m

log "Esperando a la API (puede tardar en el primer arranque)..."
wait_for_http "La API" "http://127.0.0.1:${BACKEND_PORT}/v3/api-docs" "$BACKEND_PID" 180 "$BACKEND_LOG"

if [[ -n "$FACIAL_PID" ]]; then
  log "Esperando al reconocimiento facial..."
  wait_for_tcp "El reconocimiento facial" "$FACIAL_PORT" "$FACIAL_PID" 300 "$FACIAL_LOG"
  # Puerto TCP abierto no es "listo": se exige el healthcheck gRPC.
  log "Verificando el healthcheck del reconocimiento facial..."
  wait_for_facial_health "$FACIAL_PID" 60 "$FACIAL_LOG"
fi

log "Cargando fotos de famosos desde private/famosos..."
seed_famous_embeddings

# Resumen de la carga: las fotos fallidas no tumbaron el stack, pero quedan
# registradas (famoso + archivo) para que se sepa qué revisar.
if ((${#PHOTOS_FAILED[@]} > 0)); then
  log "Carga de fotos: ${PHOTOS_LOADED} cargadas, ${#PHOTOS_FAILED[@]} fallidas: ${PHOTOS_FAILED[*]}"
  note "Los famosos con fallos no quedaron marcados; la próxima ejecución reintenta su carga."
else
  note "Carga de fotos: ${PHOTOS_LOADED} cargadas, 0 fallidas."
fi

log "Esperando al frontend..."
wait_for_http "El frontend" "http://127.0.0.1:${FRONTEND_PORT}/" "$FRONTEND_PID" 45 "$FRONTEND_LOG"

LAN_IP="$(detect_lan_ip || true)"
LOCAL_URL="http://localhost:${FRONTEND_PORT}"
LOCAL_API="http://localhost:${BACKEND_PORT}"

printf '\n%s%s listo.%s\n\n' "$BOLD" "CatchThemAll" "$RESET"
printf '  %sWeb local:%s   %s\n' "$BOLD" "$RESET" "$LOCAL_URL"
if [[ -n "$LAN_IP" && ( "$BIND_HOST" == "0.0.0.0" || "$BIND_HOST" == "::" ) ]]; then
  printf '  %sWeb LAN:%s     http://%s:%s\n' "$BOLD" "$RESET" "$LAN_IP" "$FRONTEND_PORT"
fi
printf '  %sAPI:%s         %s\n' "$BOLD" "$RESET" "$LOCAL_API"
printf '  %sSwagger:%s     %s/swagger-ui.html\n' "$BOLD" "$RESET" "$LOCAL_API"
printf '  %sLogs:%s        %s, %s y %s\n' "$BOLD" "$RESET" "$BACKEND_LOG" "$FRONTEND_LOG" "$FACIAL_LOG"
printf '  %sFotos:%s       %s/<Nombre>/ (ignorada por git)\n' "$BOLD" "$RESET" "$FAMOUS_DIR"
printf '\n  %sCtrl+C detiene API, frontend y reconocimiento facial.%s\n' "$DIM" "$RESET"
printf '  %sLa cámara necesita HTTPS o localhost; desde la IP de la LAN usá subida de archivo.%s\n\n' "$DIM" "$RESET"

# Si cualquiera de los servicios se cae, cerramos el resto y salimos.
while kill -0 "$BACKEND_PID" 2>/dev/null &&
  kill -0 "$FRONTEND_PID" 2>/dev/null &&
  { [[ -z "$FACIAL_PID" ]] || kill -0 "$FACIAL_PID" 2>/dev/null; }; do
  sleep 1
done

log "Uno de los servicios se detuvo; cerrando el resto..."
exit 1
