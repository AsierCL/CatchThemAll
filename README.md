# CatchThemAll

Pokedex de famosos con capturas por reconocimiento facial. El proyecto tiene dos piezas:

- `CatchThemAll/`: API REST en Spring Boot 4 (Java 25) con Supabase (Postgres + pgvector).
- `FacialRecognition/`: microservicio Python expuesto por gRPC (`proto/capture.proto`) que calcula los
  embeddings de los rostros con InsightFace.

## Documentación de la API

La API REST está documentada con OpenAPI 3.1 y springdoc. La fuente de verdad son las anotaciones en
el código (`@Tag`, `@Operation`, `@ApiResponses`, `@Schema`) más los metadatos de
`CatchThemAll/src/main/java/usc/enser/CatchThemAll/config/OpenApiConfig.java`.

| Recurso | Dónde |
| --- | --- |
| Swagger UI (siempre expuesto) | `http://localhost:8080/swagger-ui.html` |
| Documento JSON generado | `http://localhost:8080/v3/api-docs` |
| Documento YAML generado | `http://localhost:8080/v3/api-docs.yaml` |
| Artefacto versionado en el repo | `docs/openapi.json` |

### Regenerar `docs/openapi.json`

El artefacto lo escribe `springdoc-openapi-maven-plugin` durante la fase `integration-test`: el build
arranca la aplicación con el perfil `openapi`, le pide `/v3/api-docs`, escribe el archivo y la apaga.

```bash
cd CatchThemAll
./mvnw clean verify
```

El perfil `openapi` (`src/main/resources/application-openapi.properties`) levanta una base H2 en
memoria en el puerto `18080`, así que **no** hace falta Supabase ni el servicio gRPC para generar
la documentación.

Si el build falla en la fase de `test` con clases viejas en `target/`, es porque quedó compilado algo
que ya no existe: `clean` lo resuelve.

### Consumir la API

1. `POST /auth/register` o `POST /auth/login` devuelve un par de tokens: `token` (JWT, HS256, 15
   minutos) y `refreshToken` (opaco, 24 horas).
2. Enviar el JWT como `Authorization: Bearer <token>` en las operaciones protegidas: perfil propio
   (`GET`/`PUT`/`PATCH`/`DELETE /users/me`), amistades (`POST`/`DELETE` de `/users/{id}/friends`) y
   capturas (`identify`, `create` e historial propio). El resto (catálogo de famosos, ranking,
   perfiles básicos y búsqueda de usuarios) es lectura pública; la vista completa del perfil
   (`GET /users/{id}/full`) exige token.
3. Cuando el JWT vence, `POST /auth/refresh` lo renueva enviando el `refreshToken`. El refresh token
   se **rota** en cada llamada: el que se envió queda inválido y hay que guardar el nuevo. Reutilizar
   uno viejo devuelve `404`; uno vencido devuelve `401` y obliga a iniciar sesión otra vez.
4. Editar el perfil propio: `PUT /users/me` reemplaza los tres campos, `PATCH /users/me` aplica un
   documento JSON Patch (RFC 6902) con `Content-Type: application/json-patch+json`.
5. Todos los errores comparten el esquema `ErrorDTO`: `timestamp`, `status`, `error`, `message`,
   `path` y `details`. Las operaciones con cuota devuelven `429` con la cabecera `Retry-After`.

Los endpoints de capturas usan `multipart/form-data` con partes simples: `image` (archivo) más `name`
(texto), tanto en `POST /captures/{id}/identify` como en `POST /captures/create`; ambos exigen
autenticación y el registro de muestras (`create`) tiene cuota por usuario (600/hora).
Los valores de enum viajan en minúsculas (`legendary`, `politic`, ...).

## Puesta en marcha

La persistencia vive en Supabase (o en un Postgres local con pgvector, ver «Base local con
Docker» más abajo), así que lo primero son las credenciales. El servicio de
reconocimiento facial las lee de `FacialRecognition/.env` (copialo desde `FacialRecognition/.env.example`);
`run.sh` hace lo mismo y además exporta la URL JDBC para la API. Para arrancar la API a mano:

```bash
export SUPABASE_DB_URL="jdbc:postgresql://<host>:<puerto>/<base>"
export SUPABASE_DB_USER=...
export SUPABASE_DB_PASSWORD=...
cd CatchThemAll
./mvnw spring-boot:run            # API en localhost:8080
```

El servicio de reconocimiento facial es opcional para explorar la documentación: los endpoints de
capturas devuelven `503` mientras no esté escuchando en `localhost:9090`. Para levantarlo a mano:

```bash
cd FacialRecognition
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
PYTHONPATH=src .venv/bin/python -m capture_service.server
```

### Base local con Docker (para pruebas)

`CatchThemAll/docker-compose.yaml` levanta un Postgres 16 con pgvector en `localhost:7777`
(base `catchthemall`, usuario `usuario`, contraseña `password123`):

```bash
cd CatchThemAll
docker compose up -d          # espera a que el contenedor esté "healthy"
cd ..
```

Con la base arriba, se apuntan las variables al Postgres local y se levanta el stack:

```bash
export SUPABASE_DB_HOST=localhost
export SUPABASE_DB_PORT=7777
export SUPABASE_DB_NAME=catchthemall
export SUPABASE_DB_USER=usuario
export SUPABASE_DB_PASSWORD=password123
export SUPABASE_DB_SSLMODE=disable
./run.sh
```

El esquema lo crea Hibernate al arrancar la API (`ddl-auto=update`) y la tabla `face_embeddings`
la crea el servicio de reconocimiento. Para cargar los datos de ejemplo en la base local:

```bash
PGPASSWORD=password123 psql -h localhost -p 7777 -U usuario -d catchthemall < script.sql
```

`docker compose down` detiene la base; `docker compose down -v` borra también los datos.

### Arranque rápido de todo el stack

Desde la raíz del repo:

```bash
./run.sh
```

Carga las credenciales desde `FacialRecognition/.env` y levanta el microservicio de reconocimiento
facial (creando el venv la primera vez), la API y Vite escuchando en `0.0.0.0`, así que también podés
abrir la web desde el teléfono con `http://<IP-de-la-máquina>:5173`. Los logs quedan en
`.run/backend.log`, `.run/frontend.log` y `.run/facial.log`; `Ctrl+C` detiene API, frontend y
reconocimiento facial. La cámara requiere HTTPS o `localhost`, por lo que desde la IP de la LAN solo
funciona la subida de archivo.

Puertos configurables con `BACKEND_PORT`, `FRONTEND_PORT` y `FACIAL_PORT`; el host con `BIND_HOST`.

### Fotos privadas de famosos

Las fotos de referencia no se versionan: van en `private/famosos/<Nombre>/` (por ejemplo,
`private/famosos/Asier/`) y `private/` está en `.gitignore`. `run.sh`:

1. Arranca el servicio de reconocimiento facial y crea la extensión `vector` y la tabla `face_embeddings`.
2. Da de alta al famoso en el catálogo si no existe (categoría `Common` y tipo `Meme` por defecto).
3. Carga todas las fotos de la carpeta si el hash de los archivos cambió, y guarda el hash en
   `private/famosos/<Nombre>/.embeddings.sha256` para no repetir el trabajo.

Para cambiar la rareza o el tipo de un famoso, agregá un archivo `private/famosos/<Nombre>/.meta`:

```
category=Rare
type=Actor
```

La primera ejecución descarga el modelo `buffalo_l` de InsightFace y puede tardar varios minutos. Si
una foto no contiene exactamente una cara, la carga falla y el script muestra el archivo problemático.

Como `POST /captures/create` exige autenticación, `run.sh` crea (una sola vez) una cuenta interna
llamada `seed` para la carga: su contraseña se genera al azar y queda en `.run/seed-credentials`
(ignorado por git, con permisos 600). La cuenta aparece en el ranking con puntaje 0.


## Deploy

La base sigue en Supabase. La API se despliega en Render y la web en GitHub Pages.

### Backend + reconocimiento facial en Render (un solo contenedor)

El `Dockerfile` de la raiz construye una sola imagen con la API Spring Boot y el servicio de
reconocimiento facial (gRPC interno en `localhost:9090`); el modelo `buffalo_l` queda horneado en la
imagen.

- Nuevo **Web Service** desde el repo, *Language* Docker, *Root Directory* vacio (raiz del repo),
  *Dockerfile Path* `Dockerfile`.
- Render inyecta el puerto en `PORT` (`application.properties` lo lee) y el health check es
  `GET /actuator/health`.
- Variables de entorno (las comparten ambos procesos): `SUPABASE_DB_URL`
  (`jdbc:postgresql://<host>:<port>/<db>?sslmode=require`), `SUPABASE_DB_USER`,
  `SUPABASE_DB_PASSWORD`, `SUPABASE_DB_HOST`, `SUPABASE_DB_PORT`, `SUPABASE_DB_NAME`,
  `SUPABASE_DB_SSLMODE` (para el servicio Python) y `JWT_SECRET` (obligatorio: sin esto se usa el
  default público del repo). `CORS_ALLOWED_ORIGINS` por defecto es `https://asiercl.github.io`.
- La misma imagen corre en local o en una Raspberry Pi (arm64):

  ```bash
  docker build -t catchthemall .
  docker run --rm -p 8080:8080 --env-file .env.docker catchthemall
  ```

  El build compila `insightface` (en una Pi puede tardar bastante).
- El plan free de Render (512 MB) duerme a los 15 min de inactividad y puede quedarse corto de
  memoria con la JVM + el modelo; si pasa, usar un plan con mas RAM o correr la imagen en la Pi.

### Web en GitHub Pages

- En el repo: *Settings → Pages → Source: GitHub Actions*.
- El workflow `.github/workflows/deploy-pages.yml` buildea `Frontend/` y publica `dist/` en
  `https://asiercl.github.io/CatchThemAll/` (el `404.html` y `.nojekyll` los agrega el workflow).
- Variable del repo `VITE_API_BASE_URL` (Settings → Variables → Actions) con la URL pública de la
  API en Render; si falta, el workflow usa `https://catchthemall-api.onrender.com`.
- En el build `base` es `/CatchThemAll/` y el router usa ese mismo basename; en desarrollo sigue en
  `/`.

### Cargar el seed a mano

El seed apunta a Supabase (con las credenciales de `FacialRecognition/.env`):

```bash
PGPASSWORD='...' psql -h aws-0-eu-west-1.pooler.supabase.com -p 5432 -U postgres.<proyecto> -d postgres < script.sql
```

La contraseña de todos los usuarios del seed es `catchthemall` (login por nombre, p. ej. `Izan`;
la búsqueda del login distingue mayúsculas y minúsculas).
El script es re-ejecutable (`ON CONFLICT DO NOTHING`) y trae fotos de perfil de ejemplo.