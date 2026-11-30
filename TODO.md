# TODO — pendientes acordados

Registro de lo que le falta al proyecto y de los defectos conocidos: API REST, servicio de
reconocimiento facial, frontend, datos de ejemplo y tooling. La documentación de la API
(`docs/openapi.json`) describe el comportamiento actual, incluidas las inconsistencias listadas acá.

**Severidad**: `alta` rompe funcionalidad o expone datos; `media` da comportamiento incorrecto o
degradado en condiciones normales; `baja` es deuda, ruido o riesgo acotado.

Cuando se resuelva un punto que cambia la API hay que regenerar `docs/openapi.json` con
`./mvnw verify` (ver `README.md`) y revisar si cambia el alcance de los endpoints en
`config/OpenApiConfig.java`.

Última revisión: ronda de arreglos de bloqueantes, regresiones del commit de circuit breaker/cuotas y
seguridad. Resumen de lo que ya está resuelto y salió de este registro:

- La API exige autenticación de verdad (reglas por ruta en `SecurityConfig`; los endpoints protegidos
  devuelven `401` con `ErrorDTO` sin token), `POST /captures/create` exige token y tiene cuota, y la
  cuota agrupa por usuario autenticado y no por IP del proxy.
- El frontend consume el contrato real de `GET /famous` (`{content, page}`), la baja de cuenta llama
  a `DELETE /users/me` y el build de producción compila.
- `run.sh` y `cargar_fotos.sh` mandan el parte `name`, operan contra la misma Supabase que los
  servicios (no contra el Postgres local), cargan las credenciales desde `FacialRecognition/.env`
  y la carga de muestras usa una cuenta interna `seed` (ver `README.md`).
- Los `@CacheEvict` invalidan de verdad (`allEntries = true`), la caché de famosos distingue
  `page`/`size`, el circuit breaker ya no aplasta los errores de negocio a `503` ni abre con fotos sin
  coincidencia, el puntaje solo se suma con la primera captura de cada famoso, la JPA de los
  callbacks corre en el pool acotado y no en el hilo de gRPC, la rotación del refresh token es
  atómica (reuso → `404`), `RESOURCE_EXHAUSTED` responde `413`, el actuator expone solo `health` sin
  detalles y el TRACE de SQL salió del perfil por defecto.

Además, la historia de git se reescribió para purgar `FacialRecognition/.env` (que llegó a subirse
con credenciales reales): cualquier referencia a SHA de commits anteriores a esa purga es obsoleta.
El `.env` está ignorado y existe `FacialRecognition/.env.example`.

## 0. Decisiones aceptadas (a propósito)

No son pendientes: son decisiones tomadas para el alcance académico del proyecto, registradas con su
riesgo por si el alcance cambia.

### 0.1 — Secreto JWT con default en el repositorio

`application.properties:23` define
`security.jwt.secret=${JWT_SECRET:dev-only-secret-change-me-0123456789abcdef}`. Sin `JWT_SECRET`
la aplicación arranca firmando con un secreto público. Si algún día se despliega de verdad, lo
primero es exigir la variable y fallar al arrancar si falta.

### 0.2 — Swagger y OpenAPI abiertos

`springdoc` y `swagger-ui` quedan habilitados sin condición de perfil (y `SecurityConfig` permite el
acceso anónimo a `/v3/api-docs/**` y `/swagger-ui/**`), a propósito para el proyecto académico.

### 0.3 — Tokens en `localStorage` y logout sin revocación

El frontend guarda el par JWT + refresh en `localStorage` (`Frontend/src/api/tokens.ts`) y el logout
solo borra el almacenamiento local: no hay endpoint de revocación, así que el refresh token sigue
válido hasta 24 h. Un XSS se lleva el par completo; asumido.

## 1. Backend Java (API REST)

### 1.1 `media` — gRPC en texto plano y canal configurado que se ignora

`CatchThemAllApplication.java:9` fija `@ImportGrpcClients(types = ...)` sin `target`, así que el canal
resuelto es el virtual `default` y la propiedad
`spring.grpc.client.channels.user-service.address` (`application.properties:15`) nunca se usa: la
dirección funciona por coincidencia con el fallback `static://localhost:9090`. `secure=false`
(`application.properties:17`) deja el canal sin TLS.

Qué falta: cablear el canal nombrado (o el `target` desde `@Value`) y habilitar TLS fuera de
desarrollo.

### 1.2 `media` — Capturas sin unicidad `(userId, famousId)`

`Captures` no declara ninguna restricción única y `identify` persiste una fila por identificación,
así que se acumulan capturas repetidas del mismo famoso por el mismo usuario. El puntaje ya solo se
suma con la primera captura (`ScoreServiceImpl.finishFuture`), pero el historial y los conteos
siguen inflándose.

Qué falta: restricción única `(userId, famousId)` (o semántica explícita de repetición) y decidir qué
hace `identify` con una repetición.

### 1.3 `media` — El umbral de similitud no está definido como regla de negocio

La constante y el guard de `CaptureServiceImpl` quedaron comentados (ex
`CAPTURE_SIMILARITY_THRESHOLD = 0.8`), así que Java persiste cualquier identificación aceptada,
mientras el servicio Python usa `0.7` para aceptar y `0.85` para insertar muestras automáticamente.
La misma "similitud" decide distinto según la capa, y el auto-aprendizaje de muestras no está
documentado en `proto/capture.proto` ni en el README.

Qué falta: una sola capa decide (o constantes nombradas compartidas), decidir si el umbral de Java
existía por algo, y documentar (o desactivar) la inserción automática de Python.

### 1.4 `media` — `create` no valida la imagen vacía en el servicio

`CaptureController.create` sí rechaza una imagen vacía, pero `CaptureServiceImpl.create` llama a
`image.getBytes()` sin guardas (a diferencia de `identify`). Cualquier otro llamador del servicio
rompe con `NullPointerException` o persiste una muestra vacía.

### 1.5 `media` — El email único es sensible a mayúsculas en la base

`AuthServiceImpl.register` normaliza a minúsculas antes de `existsByEmail` y `User.email` es
`unique = true`, pero en Postgres la unicidad distingue mayúsculas. Si en algún momento se escribe
sin normalizar, `Ada@x` y `ada@x` conviven.

Sin confirmar: depende de la colación y del índice reales; se confirma consultando el esquema en
Supabase.

### 1.6 `media` — N+1 y agregados globales por cada lectura

`UserServiceImpl.toResponse` calcula `captureCount` y `friendIds` con consultas por usuario, así que
cada listado dispara una consulta por elemento. En famosos, `FamousServiceImpl.withStatistics`
llama a `findCaptureStatisticsForAll()` (el agregado de la tabla completa) en cada *miss* de caché.

Qué falta: `@EntityGraph`/`fetch join`, proyecciones de conteo o contadores mantenidos.

### 1.7 `media` — Sin CORS

No hay `CorsConfigurationSource` en `SecurityConfig`. En desarrollo no hace falta (el proxy de Vite
mismo origen), pero un despliegue con frontend y API en orígenes distintos queda bloqueado por el
navegador. (El límite de intentos de la versión anterior ya existe: `@RateLimited` + interceptor.)

Qué falta: decidir si el despliegue siempre vive en el mismo origen; si no, CORS explícito.

### 1.8 `baja` — `ShallowEtagHeaderFilter` recalcula el ETag sobre respuestas cacheadas y asíncronas

`HttpCacheConfig` envuelve todas las respuestas, incluidas las listas servidas desde Caffeine y los
`CompletableFuture` de gRPC: el filtro bufferea el cuerpo completo para hashearlo en cada `GET`.

### 1.9 `baja` — Javadocs y `@Operation` contradictorios con el código actual

- `identify` documenta el rechazo por propiedad como `500` (`CaptureController`, texto del
  `@Operation` y un `@ApiResponse` `500`), pero desde hace tiempo responde `403`; lo mismo con el
  `name` vacío (hoy es `400`).
- `register` declara `@ResponseStatus(CREATED)` (`201`) pero su `@ApiResponse` dice `200`
  (`AuthController`).
- El `@Operation` de `DELETE /users/me` hereda la descripción de la ruta vieja ("No verifica que el
  usuario autenticado coincida con `{id}`") y el método sigue declarando
  `throws AccessDeniedException` sin lanzarla.
- El `example` de `RefreshRequest` sugiere un UUID, pero el token real es Base64url de 43 caracteres.
- El `429` con `Retry-After` está documentado solo en `create`; el resto de los endpoints con
  `@RateLimited` (login, register, refresh, identify, `PUT`/`PATCH /users/me`) no lo mencionan.

Qué falta: limpiar los textos y regenerar `docs/openapi.json`.

### 1.10 `baja` — Restos sin uso

- `FamousRepository.findByType`/`findByCategory` y `CaptureRepository.findByFamous`/
  `findByCaptureFamousAndUser` no tienen llamadores.
- `UserController.delete` declara `throws AccessDeniedException` que nunca lanza.
- `Frontend/src/components/ui/Field.tsx` exporta un `Select` sin ningún uso.

### 1.11 `baja` — Deuda en `pom.xml`

`protobuf-maven-plugin` se resuelve sin versión fijada (build no reproducible) y `zjsonpatch` viene
del groupId fork `io.github.vishwakarma`; conviene confirmar que es el mantenido.

## 2. Servicio de reconocimiento facial (Python y proto)

### 2.1 `alta` — El cliente gRPC no tiene deadline y el servidor no tiene healthcheck

No hay `withDeadlineAfter` en los stubs de `CaptureServiceImpl` ni
`add_health_servicer`/timeouts en `server.py`. Si el servicio Python se cuelga, el
`CompletableFuture` del controlador queda pendiente indefinidamente: el circuit breaker solo ve
errores completados, nunca un cuelgue. `run.sh` solo comprueba que el puerto TCP abra. El `504`
documentado en OpenAPI no tiene hoy ningún mecanismo que lo produzca.

Qué falta: deadline en el stub (mapeado a `504`), health service en Python y *readiness* real en
`run.sh`.

### 2.2 `alta` — `FACIAL_PORT` se ignora

`run.sh` ofrece `FACIAL_PORT` y espera ese puerto, pero `server.py` escucha siempre en
`"[::]:9090"` y el cliente Java apunta fijo a `localhost:9090`. Cambiar la variable rompe el arranque
de forma confusa.

Qué falta: pasar el puerto al servidor y al cliente, o eliminar la variable.

### 2.3 `media` — Un solo cursor y un lock global serializan todo

`service.py` comparte un `cursor` de psycopg2 protegido por un `Lock` para todas las peticiones. Las
consultas se serializan y, si la conexión con Supabase se cae, el cursor queda muerto para todos los
hilos sin reconexión ni pool.

Qué falta: pool de conexiones (uno por petición) y reconexión.

### 2.4 `media` — Errores de base sin mapear y fuga de detalle interno

`find_embedding` no envuelve la consulta en `try`: un error de psycopg2 cae como `UNKNOWN` → `500` en
la API. `compare_embedding` devuelve `0.0` en silencio cuando las dimensiones no coinciden (se lee
como "no coincide" en vez de "dato corrupto"), y el INSERT de muestras devuelve el mensaje del driver
al cliente, exponiendo detalles de SQL.

### 2.5 `media` — El modelo se descarga en runtime sin pin

`server.py` carga `FaceAnalysis(name="buffalo_l")`: la primera ejecución descarga los pesos de
internet sin checksum ni alternativa offline.

### 2.6 `media` — El proto está duplicado y el código generado se versiona

`proto/capture.proto` y `CatchThemAll/src/main/proto/capture.proto` son copias sin verificación de
igualdad (hoy son idénticas, pero pueden divergir en silencio), y
`FacialRecognition/src/capture_service/generated/*` se versiona compilado.

Qué falta: una sola fuente para el proto (o un check de diff en CI) y generar el código en build.

### 2.7 `media` — Sin tests, lint, Dockerfile ni CI

`FacialRecognition/` no tiene `test_*.py`, `pyproject.toml` ni `Dockerfile`: el servicio que decide
identificaciones no tiene ninguna red de seguridad.

### 2.8 `baja` — `FAILED_PRECONDITION` para "la imagen no tiene caras"

`service.py` responde `FAILED_PRECONDITION` cuando no detecta una cara, y la API lo mapea a `422`.
La semántica es discutible (`INVALID_ARGUMENT` encaja mejor) y no está documentada en el proto.

### 2.9 `baja` — El arranque no valida las variables de entorno

`server.py` usa `os.getenv("SUPABASE_DB_*")` sin comprobar que existan: si falta el `.env`, psycopg2
muere con un error críptico de socket Unix en vez de un mensaje claro. Además
`SUPABASE_DB_SSLMODE` está definido en el `.env` pero el código fija `sslmode="require"` y la ignora.

## 3. Frontend

### 3.1 `media` — El `ErrorBoundary` existe pero nadie lo monta

`src/components/layout/ErrorBoundary.tsx` no se usa en `main.tsx` ni en `App`: cualquier excepción en
render desmonta el árbol entero y deja la pantalla en blanco en lugar de la consola de error
preparada.

### 3.2 `media` — `errors.ts` no conoce el `429` ni el `405`

`STATUS_COPY` no tiene entrada para `429`, así que un usuario que agota la cuota (login, capturas)
ve "Algo salió mal" sin pista del `Retry-After`. El `405` (llamada a una ruta que no existe) sufre lo
mismo.

### 3.3 `media` — Con error de validación se pierde el hint en `Textarea` y `Select`

`Field.tsx` combina hint y error en `aria-describedby` para `Input`, pero `Textarea` y `Select`
siguen con `error ? undefined : hintId`: el hint desaparece del árbol accesible al fallar.

### 3.4 `baja` — La compensación de cuatro peticiones sigue en `famousApi.list`

Si la primera respuesta del catálogo viene vacía (p. ej. la carga aún no terminó), el frontend
re-pide las cuatro categorías y une resultados. La clave de caché del backend ya distingue
`page`/`size`, pero una entrada vacía recién creada sigue ocultando el catálogo 5 minutos: la
compensación sigue siendo necesaria mientras no haya invalidación de `famous` al dar de alta un
famoso.

### 3.5 `baja` — Toda la paginación es en cliente

El catálogo se pide entero (`size=2000`) y las páginas recortan (`PokedexPage`, `RankingPage`,
`MyPokedexPage`, `FriendsPage`). Con el volumen actual sobra; si el catálogo crece, conviene paginar
de servidor o virtualizar.

### 3.6 `baja` — El avatar trata `photoUrl: ""` como URL válida

Tras "Quitar foto" el backend persiste cadena vacía y `Avatar` renderiza `<img src="">` (icono roto
hasta que `onError` cae a las iniciales). Convendría normalizar `""` como ausente en ambos lados.

### 3.7 `baja` — La foto de cámara se nombra `.png` pero es JPEG

`CapturePage` llama a `canvas.toBlob(..., 'image/jpeg', 0.92)` y la nombra `captura-camara.png`: el
multipart viaja con un filename que miente sobre el tipo.

### 3.8 `baja` — Un fallo de red en el arranque degrada una sesión válida

`AuthContext` pasa a anónimo si `GET /users/me` falla por red durante el bootstrap, con los tokens
intactos: `RequireAuth` manda al login a un usuario con sesión válida (decisión comentada en el
código, pero dura tras un corte puntual).

### 3.9 `baja` — Detalles en `RankingPage`

`entries.slice(3)` se crea en cada render (invalida el memo de `usePagination`) y el cálculo de
posiciones hardcodea el tamaño de página 20.

## 4. Datos de ejemplo y scripts

### 4.1 `alta` — El seed no puede iniciar sesión

`script.sql` inserta `password_hash='BCRYPT_HASH'` como literal en los diez usuarios: no es un hash
bcrypt válido, así que ninguno puede autenticarse y todas las pruebas arrancan registrando cuentas
nuevas.

Qué falta: hashes reales de desarrollo, o documentar que el seed requiere `POST /auth/register`.

### 4.2 `media` — `pokedex_number` duplicado en el seed

El seed repite los números `6`, `7` y `8`. Con la unicidad declarada en `Famous`, el seed puede
directamente fallar contra un esquema recién creado por Hibernate; contra el esquema viejo, los
duplicados ya existentes pueden impedir crear el índice único. Revisar el estado real en Supabase
antes de volver a ejecutarlo.

Qué falta: renumerar a `21`, `22`, `23` y verificar el índice único en la base.

### 4.3 `media` — Todo el seed tiene `photo_url` en `NULL`

Ni usuarios ni capturas traen foto de perfil, así que el seed no ejercita el camino de avatares que
el frontend ya muestra. (Ojo: `script.sql` también inserta `photo_url` en `captures`, columna que la
entidad ya no mapea; revisar el insert contra el esquema actual.)

### 4.4 `media` — No hay usuario administrador ni roles

`script.sql` no incluye columna de rol ni usuario admin, mientras la rama `feat/admin-famous-upload`
asume administración. Sin seed admin no se puede probar ese camino.

### 4.5 `baja` — El seed no es determinista ni re-ejecutable

Usa `NOW() - INTERVAL` para las capturas e `INSERT` sin `ON CONFLICT`: cada carga genera timestamps
distintos y la segunda ejecución falla por clave primaria duplicada.

### 4.6 `media` — `run.sh` aborta todo el entorno por una foto

El bucle de carga de muestras llama a `fail` si una foto no se detecta: se caen API, frontend y
servicio facial juntos en lugar de reportar esa foto y seguir.

### 4.7 `media` — `run.sh` reutiliza un proceso facial viejo sin verificarlo

Si el puerto de reconocimiento está ocupado, se asume que el proceso existente sirve: puede ser un
binario viejo, con otro modelo u otra base, y enmascara el bug que se está probando. Tampoco espera
nada al reutilizar.

Qué falta: healthcheck real (ver 2.1) antes de reutilizar.

### 4.8 `media` — `docker-compose.yaml` es infra muerta

Nada del stack usa ya el Postgres local (todo apunta a Supabase), pero el archivo sigue en el repo con
credenciales viejas en claro y sin healthcheck. Decidir: eliminarlo o documentarlo como alternativa
local (y entonces actualizar credenciales y healthcheck).

### 4.9 `baja` — `run.sh` instala dependencias sin lock

`run.sh` ejecuta `npm install` en vez de `npm ci` (existe `package-lock.json`), así que dos arranques
con el mismo commit pueden resolver versiones distintas.

### 4.10 `media` — Basura versionada

Sigue trackeada la basura histórica: siete archivos de `.idea/` raíz, cinco de
`FacialRecognition/.idea/`, `.vscode/launch.json`, `FacialRecognition/image.jpg` (380 KB de foto
personal) y seis `.pyc` de `__pycache__` (dos de ellos re-commiteados en el último commit). El
`.gitignore` ya excluye `__pycache__/`, pero no destrackea lo ya versionado.

Qué falta: `git rm --cached` de todo eso y reglas en `.gitignore` para `.idea/`, `.vscode/` y
`*.log`.

## 5. Proceso, documentación y CI

### 5.1 `alta` — No hay CI; el backend y el Python tienen cero tests

No existe `.github/` ni ningún workflow. El frontend tiene 22 tests (vitest) y el build/lint
funcionan, pero el backend no tiene `src/test` ni `spring-boot-starter-test`, y el servicio Python no
tiene ni un test. `docs/openapi.json` solo se regenera cuando alguien corre `./mvnw verify` a mano,
así que puede quedar desactualizado sin que nadie lo note (ya pasó una vez: un commit rompió el
build de producción del frontend y no hubo CI que lo cazara).

Qué falta: un workflow mínimo que corra `./mvnw verify`, `npm ci && npm test && npm run build` y
lint/test de Python; y al menos tests backend de rotación de refresh (reuso → `404`), cuotas
(`429` + `Retry-After`), circuit breaker (apertura y códigos del fallback), invalidación de caché y
contratos de paginación.

### 5.2 `baja` — Rama local basada en la historia reescrita

`fix/frontend-fixes-varios` quedó basada en la historia previa a la purga del `.env` (divergencia
completa contra `origin/main`): antes de seguir trabajándola hay que recrearla desde la historia
actual.
