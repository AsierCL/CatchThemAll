#!/usr/bin/env bash

DIRECTORIO="./fotos de prueba"
API="http://localhost:${BACKEND_PORT:-8080}/captures/create"

if [[ ! -d "$DIRECTORIO" ]]; then
    echo "Error: no existe el directorio '$DIRECTORIO'"
    exit 1
fi

# La carga de muestras exige autenticacion. Se usa la misma cuenta "seed" que
# run.sh: la contraseña viene de SEED_PASSWORD o de .run/seed-credentials (el
# archivo que crea run.sh la primera vez).
SEED_USER="${SEED_USER:-seed}"
SEED_PASSWORD="${SEED_PASSWORD:-}"
if [[ -z "$SEED_PASSWORD" && -f "./.run/seed-credentials" ]]; then
    SEED_PASSWORD="$(sed -n 's/^SEED_PASSWORD=//p' "./.run/seed-credentials" | head -n 1)"
fi
if [[ -z "$SEED_PASSWORD" ]]; then
    echo "Error: falta la contraseña de la cuenta seed."
    echo "Definila con SEED_PASSWORD=... o arrancá ./run.sh una vez (él la genera y guarda en .run/seed-credentials)."
    exit 1
fi

TOKEN="$(curl -sS --max-time 15 -X POST "http://localhost:${BACKEND_PORT:-8080}/auth/login" \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"${SEED_USER}\",\"password\":\"${SEED_PASSWORD}\"}" \
    | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"

if [[ -z "$TOKEN" ]]; then
    echo "Error: no se pudo autenticar a '${SEED_USER}'. Revisá la contraseña (SEED_PASSWORD)."
    exit 1
fi

total=0
correctas=0
errores=0

while IFS= read -r -d '' imagen; do
    archivo=$(basename "$imagen")

    # Extraer nombre y versión: braddpitt_1.jpg -> braddpitt
    if [[ "$archivo" =~ ^(.+)_([0-9]+)\.(jpg|jpeg|png|webp)$ ]]; then
        nombre="${BASH_REMATCH[1]}"
    else
        echo "[SKIP] Nombre no válido: $archivo"
        continue
    fi

    echo "Procesando: $archivo (nombre=$nombre)"

    respuesta=$(curl -sS \
        -w $'\n%{http_code}' \
        -X POST "$API" \
        -H "Authorization: Bearer ${TOKEN}" \
        -F "image=@${imagen}" \
        --form-string "name=${nombre}")

    codigo=$(printf '%s\n' "$respuesta" | tail -n 1)
    cuerpo=$(printf '%s\n' "$respuesta" | sed '$d')

    total=$((total + 1))

    if [[ "$codigo" == "201" ]]; then
        echo "[OK] $archivo"
        correctas=$((correctas + 1))
    else
        echo "[ERROR] $archivo (HTTP $codigo)"
        echo "$cuerpo"
        errores=$((errores + 1))
    fi

done < <(find "$DIRECTORIO" -maxdepth 1 -type f \
    \( -iname '*.jpg' -o -iname '*.jpeg' \
       -o -iname '*.png' -o -iname '*.webp' \) \
    -print0)

echo
echo "========== RESUMEN =========="
echo "Total: $total"
echo "Correctas: $correctas"
echo "Errores: $errores"
