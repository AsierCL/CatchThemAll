# TODO — pendientes acordados

Registro de lo que le falta al proyecto y de los defectos conocidos: API REST, servicio de
reconocimiento facial, frontend, datos de ejemplo y tooling. La documentación de la API
(`docs/openapi.json`) describe el comportamiento actual, incluidas las inconsistencias listadas acá.

**Severidad**: `alta` rompe funcionalidad o expone datos; `media` da comportamiento incorrecto o
degradado en condiciones normales; `baja` es deuda, ruido o riesgo acotado.

Cuando se resuelva un punto que cambia la API hay que regenerar `docs/openapi.json` con
`./mvnw verify` (ver `README.md`) y revisar si cambia el alcance de los endpoints en
`config/OpenApiConfig.java`. Los arreglos van en una rama aparte de errores lógicos.

Última revisión: escaneo completo del repositorio. Se quitaron cinco puntos de la versión anterior
porque ya están resueltos: `PUT`/`PATCH /users/me` con el `id` irresoluble, el `500` por rechazo de
propiedad en los endpoints de amistad, el `500` al agregarte a vos mismo como amigo, la acumulación de
refresh tokens en cada login y el TTL de 24 h de `GET /famous` (la configuración vigente es de 5
minutos: el `PT24H` es solo el default del `@Value`).

## 1. Seguridad y sesión

### 1.1 `alta` — El filtro de seguridad deja pasar todas las peticiones

`SecurityConfig.java:53,56` deshabilita `csrf` y deja `.anyRequest().permitAll()`. Está así a
propósito para facilitar las pruebas en desarrollo y se va a cambiar en las versiones finales.

Estado en la documentación: `bearerAuth` está declarado y las operaciones que resuelven el usuario
autenticado lo marcan como requerido (`GET /users/me`, `PUT`/`PATCH /users/me`, `POST` y `DELETE` de
`/users/{id}/friends`, `POST /captures/{id}/identify`, `GET /captures/me` y
`GET /captures/me/{captureId}`), pero el servidor no rechaza una petición sin token en las que no
tocan al usuario autenticado.

### 1.2 `alta` — Secreto JWT con default público

`application.properties:21` define `security.jwt.secret=${JWT_SECRET:dev-only-secret-change-me-...}`.
Si `JWT_SECRET` no está definido, la aplicación arranca en cualquier entorno firmando HS256 con un
secreto que está en el repositorio, así que cualquiera puede fabricar tokens válidos.

Qué falta: exigir la variable y fallar al arrancar cuando falta, en lugar de caer a un default.

### 1.3 `alta` — `DELETE /users/me` rompe la clave foránea de los refresh tokens

`User.refreshToken` es `@OneToMany(mappedBy = "user")` sin `cascade` (`User.java:60-61`) y
`UserServiceImpl.delete` borra el usuario y sus amistades pero nunca sus `RefreshToken`
(`UserServiceImpl.java:128-137`). Como `RefreshToken.user` es `@JoinColumn(nullable = false)`
(`RefreshToken.java:29-31`), cualquier usuario que se haya logueado al menos una vez recibe un `500`
al borrar su cuenta.

Qué falta: `cascade = REMOVE` en la colección o borrado explícito de los tokens antes del usuario.

### 1.4 `alta` — Los tokens del frontend viven en `localStorage`

`Frontend/src/api/tokens.ts:6,39-43` guarda JWT y refresh token en `localStorage` bajo
`catchthemall.tokens`. Cualquier XSS se lleva el par completo, y el refresh dura 24 horas.

Qué falta: decidir el modelo (memoria + cookie `httpOnly`, o al menos CSP y TTL corto) y documentar
el riesgo asumido.

### 1.5 `alta` — Credenciales de base de datos hardcodeadas en el servicio Python

`FacialRecognition/src/capture_service/server.py:14-20` conecta con
`database="catchthemall", user="usuario", password="password123", host="localhost", port="7777"`
como literales. Además del secreto en el código, el servicio no arranca en ningún entorno distinto al
de desarrollo local.

Qué falta: leer `DATABASE_URL` o variables separadas con defaults de desarrollo.

### 1.6 `media` — gRPC en texto plano y canal configurado que se ignora

`CatchThemAllApplication.java:9-12` fija `@ImportGrpcClients(target = "localhost:9090")`, así que la
propiedad `spring.grpc.client.channels.user-service.address` de `application.properties:13` nunca se
usa y la dirección no es configurable. `secure=false` (`application.properties:15`) deja el canal sin
TLS.

Qué falta: usar el canal nombrado (o `@Value` en el target) y habilitar TLS fuera de desarrollo.

### 1.7 `media` — El refresh token es el SHA-256 de un JWT que se descarta

`RefreshTokenService.create` construye un JWT con `jti`, lo hashea y guarda el hash
(`RefreshTokenService.java:44-65`), pero `AuthServiceImpl` devuelve `refreshToken.getToken()`, o sea
**el hash**, como token opaco (`AuthServiceImpl.java:80-81,105-106`). Consecuencias: el hash es a la
vez verificador almacenado y credencial del cliente, así que hashearlo no protege de nada si se filtra
la base; el `jti` del JWT descartado no sirve para revocar; y el ejemplo de `RefreshRequest.java:24`
sugiere un UUID cuando el valor real es un hex de 64 caracteres.

Qué falta: decidir el diseño (secreto aleatorio opaco + hash guardado, o JWT verificable) y alinear el
ejemplo y la descripción de `RefreshRequest`.

### 1.8 `media` — `DELETE /users/{id}` no verifica el dueño del perfil

A diferencia de `PUT`, `PATCH` y `DELETE /users/{id}/friends/{friendId}`, el borrado de cuenta no
compara el path con el usuario del token: cualquiera puede eliminar la cuenta de otro
(`UserController.java:234-236`, ya ni siquiera declara el `{id}`).

Qué falta: moverlo a `DELETE /users/me` o validar la propiedad como en las amistades.

### 1.9 `media` — Swagger y OpenAPI siempre expuestos

`application.properties:37-41` deja `springdoc.api-docs.enabled=true`,
`swagger-ui.enabled=true` y `try-it-out-enabled=true` sin condición de perfil. En producción eso
publica el mapa completo de la API y permite ejecutar peticiones desde el navegador.

Qué falta: habilitarlo solo en el perfil de desarrollo (`@Profile` o propiedades por entorno).

### 1.10 `media` — Sin CORS ni límite de intentos

No hay `CorsConfigurationSource` en `SecurityConfig` ni dependencia de rate limiting en `pom.xml`, y
`/auth/login` acepta intentos sin cota. `Frontend/vite.config.ts:6-7` lo asume explícitamente ("La API
no define CORS, así que el navegador nunca llama a otro origen").

Sin confirmar: hace falta saber si el despliegue prevé un gateway que lo compense.

### 1.11 `media` — El servicio Python no limita el tamaño de las imágenes

`FacialRecognition/src/capture_service/service.py:6-19` decodifica el `bytes` recibido con
`np.frombuffer` + `cv2.imdecode` sin comprobar cantidad de bytes, dimensiones ni píxeles totales, y
`server.py:30-39` crea el servidor gRPC sin `max_receive_message_length`. Una imagen comprimida muy
grande agota la memoria del proceso.

Qué falta: límite de bytes y de dimensiones antes de decodificar, respondiendo `RESOURCE_EXHAUSTED`.

## 2. API REST: contratos y validación

### 2.1 `alta` — `identify` rechaza por propiedad con la excepción equivocada → `500`

`CaptureController.java:4,106-109` lanza `java.nio.file.AccessDeniedException`, pero
`GlobalExceptionHandler.java:91-95` solo captura `org.springframework.security.access.AccessDeniedException`.
Son clases distintas, así que el rechazo cae en `handleUnexpected` y responde
`500 unexpected error` en lugar de `403`.

Qué falta: usar la excepción de Spring Security (o `ApiException` con `FORBIDDEN`) y documentar `403`.

### 2.2 `alta` — El handler de validación multipart no puede ejecutarse

`GlobalExceptionHandler.java:40-45` registra `handleValidation` para
`MethodArgumentNotValidException` **y** `HandlerMethodValidationException`, pero el parámetro del
método es solo `MethodArgumentNotValidException`. Cuando falla un `@RequestPart @NotBlank` (los partes
de texto de `create` e `identify`), Spring selecciona ese handler e intenta inyectar la excepción
lanzada; al no ser asignable al tipo declarado no hay resolver posible y la petición termina en `500`
con `IllegalStateException: ... No suitable resolver`, en lugar de `400`.

Qué falta: dos métodos separados o un parámetro común con `instanceof` para armar los `details`.

### 2.3 `media` — El parte de texto se llama `data` en `create` y `name` en `identify`

`POST /captures/create` espera `image` + `data`, y `POST /captures/{id}/identify` espera
`image` + `name` (`CaptureController.java:118-131,158-171`). Son el mismo concepto con dos nombres, y
en `create` el nombre `data` sugiere un JSON que no existe: es texto plano.

Qué falta: unificar en `name`.

### 2.4 `media` — `captured` se calcula antes de persistir y no hay unicidad de capturas

En `CaptureServiceImpl.identify` el campo `captured` se resuelve con
`captureRepository.existsByFamousAndUser(...)` antes de guardar la captura nueva
(`CaptureServiceImpl.java:95`), así que la primera captura de un famoso siempre devuelve `false`.
Además no existe restricción de unicidad, así que se acumulan capturas repetidas del mismo famoso por
el mismo usuario.

Qué falta: decidir la semántica y el nombre del campo, agregar la restricción única
`(userId, famousId)` y recalcularlo después del `save` si corresponde.

### 2.5 `media` — El umbral de similitud nunca se aplica

`CaptureServiceImpl.java:41` define `CAPTURE_SIMILARITY_THRESHOLD = 0.8` y
`recordIfCaptured` (`CaptureServiceImpl.java:177-188`) lo usa, pero ese método **no se llama desde
ningún lado**. `identify` persiste toda identificación, incluso con similitud cercana a cero, y además
suma puntaje cuando `captured` es falso.

Qué falta: decidir si el umbral es regla de negocio; si lo es, cablearlo en `identify` y documentar el
rechazo; si no, borrar el método y la constante.

### 2.6 `media` — Ningún listado pagina

`GET /users`, `GET /users/ranking`, `GET /users/{id}/friends`, `GET /famous` y `GET /captures/me`
devuelven la colección completa, y además se cachean enteras. Un catálogo o un historial grande se
sirve en una sola respuesta y el frontend lo renderiza completo.

Qué falta: `page`/`size` con un máximo, o al menos un límite duro documentado.

### 2.7 `baja` — La resolución case-insensitive de enums está implementada tres veces

La misma política (recortar espacios, comparar sin distinguir mayúsculas, rechazar lo desconocido)
vive en `FamousCategories.fromValue`, en `FamousTypes.fromValue` y en
`EnumConversionConfig.CaseInsensitiveEnumConverter`. Si cambia la semántica hay que tocar los tres
lugares.

### 2.8 `baja` — Restos sin uso

- `presentation/dto/CaptureCreateRequest.java` quedó **vacío** (0 bytes) desde que el multipart se
  aplanó y el servicio recibe un `String`.
- `presentation/dto/CaptureCreateResponse.java` es un DTO vacío que ningún endpoint devuelve.
- `FamousRepository` conserva consultas sin uso (`findByType`, `findByCategory` y compañía).
- `UserController.delete` declara `throws AccessDeniedException` sin lanzarla nunca
  (`UserController.java:235`): sugiere un guard que no existe.

### 2.9 `media` — `create` no valida la imagen vacía en el servicio

`CaptureController.create` sí rechaza una imagen vacía, pero `CaptureServiceImpl.create`
(`CaptureServiceImpl.java:129-131`) llama a `image.getBytes()` sin guardas, a diferencia de `identify`
que sí las tiene (`CaptureServiceImpl.java:64-66`). Cualquier otro llamador al servicio rompe con
`NullPointerException` o persiste una muestra vacía.

## 3. Transacciones, JPA y concurrencia

### 3.1 `alta` — La captura se persiste en otro hilo y fuera de transacción

`CaptureServiceImpl.identify` carga `User` y `Famous` en el hilo HTTP, y después
`captureRepository.save(...)` corre dentro de `Futures.transform(..., grpcExecutor)`
(`CaptureServiceImpl.java:86-105`), sin `@Transactional`. Con entidades detached, colecciones lazy
(`Famous`, `User.captures`) y una escritura que no es atómica con `updateScore`, el camino feliz
funciona por suerte, no por diseño.

Qué falta: resolver el futuro y persistir en el hilo transaccional del controlador.

### 3.2 `media` — `register` no es transaccional

`AuthServiceImpl.register` guarda el `User` y luego el `RefreshToken`
(`AuthServiceImpl.java:85-107`), sin `@Transactional`. Si la segunda escritura falla queda una cuenta
creada sin sesión y sin forma de reintentar el registro (el nombre ya está tomado).

### 3.3 `media` — El puntaje se actualiza con un `@Modifying` sin transacción

`UserRepository.updateScore` es una consulta `@Modifying` y `ScoreServiceImpl.updateScore` no declara
`@Transactional`. La llamada ocurre dentro del `onSuccess` del futuro gRPC, o sea fuera de cualquier
transacción, así que la actualización probablemente lance `TransactionRequiredException`.

Peor: al ejecutarse dentro de `onSuccess` (`CaptureServiceImpl.java:107-115`), la excepción no completa
el `CompletableFuture` que espera el controlador, con lo que la petición puede quedarse colgada hasta
el timeout en lugar de devolver un error.

Sin confirmar: hace falta el servicio gRPC levantado para llegar a ese camino.

### 3.4 `media` — El pool de hilos de los callbacks no tiene cota

`AsyncConfig.java:11-15` expone `Executors.newCachedThreadPool()` como `grpcExecutor`, compartido por
todos los callbacks de gRPC. Bajo carga crea hilos sin límite, sin cola y sin política de rechazo.

Qué falta: `ThreadPoolExecutor` acotado con cola y rechazo explícito.

### 3.5 `media` — `Famous.name` y `pokedex_number` no son únicos

`Famous.java` no declara `unique = true` en ninguna columna, pero `FamousRepository.findByName`
(`FamousRepository.java:15`) devuelve un `Optional` y `CaptureServiceImpl` asume el primer resultado.
Un duplicado rompe la identificación de forma silenciosa y desordena el ranking por `pokedexNumber`.

Qué falta: restricción única (idealmente insensible a mayúsculas para el nombre).

### 3.6 `media` — El email único es sensible a mayúsculas en la base

`AuthServiceImpl.register` normaliza a minúsculas antes de `existsByEmail`
(`AuthServiceImpl.java:90-94`) y `User.email` es `unique = true` (`User.java:34-35`), pero en Postgres
la unicidad distingue mayúsculas. Si en algún momento se escribe sin normalizar, `Ada@x` y `ada@x`
conviven.

Sin confirmar: depende de la colación y del índice reales; se confirma consultando el esquema en la
base.

### 3.7 `media` — N+1 y agregados globales por cada lectura

`UserServiceImpl.toResponse` calcula `captures.size()` y `friendIds` por usuario
(`UserServiceImpl.java:186-197`), así que cada listado dispara una consulta por colección. En famosos,
`FamousServiceImpl.findAll` llama a `findCaptureStatisticsForAll()` en cada *miss* de caché, que
agrega la tabla completa.

Qué falta: `@EntityGraph`/`fetch join`, proyecciones de conteo, o contadores mantenidos.

### 3.8 `baja` — La columna `Captures.photo_url` está muerta

`Captures.java:47` mapea `photo_url` y nunca se asigna: en `CaptureServiceImpl` el
`capture.setPhotoUrl(...)` está comentado (`CaptureServiceImpl.java:97`). Es una columna que no existe
en el modelo de datos real.

Qué falta: eliminarla o poblarla y documentarla.

### 3.9 `baja` — Doble `Instant.now()` en la expiración del refresh

`RefreshTokenService.create` calcula el vencimiento del claim y el de la entidad con dos `now`
distintos (`RefreshTokenService.java:43-59`). La deriva es mínima pero hace que el JWT y la fila
discrepen por milisegundos.

### 3.10 `baja` — `findByUserId` devuelve `null` y puede reventar

`UserRepository.findByUserId` devuelve `User`, no `Optional`, y `RefreshTokenService.create` lo
desreferencia sin comprobar (`RefreshTokenService.java:40-44`). Si el usuario desaparece entre el
login y la creación del token, hay `NullPointerException` en vez de `404`.

## 4. Caché e invalidación

### 4.1 `media` — La caché de `GET /famous` congela las estadísticas y nadie la invalida

`FamousServiceImpl.findAll` usa `@Cacheable(cacheNames = "famous")` con la vigencia de
`cache.famous.ttl` (`application.properties:26`, **5 minutos**), sin ningún `@CacheEvict`. La
respuesta incluye `captureCount` y `collectorCount`, así que tras cada captura el catálogo sigue
mostrando conteos viejos hasta que expire la entrada.

### 4.2 `media` — La caché de `GET /captures/me` no se invalida al registrar una captura

`CaptureServiceImpl.findMine` usa `@Cacheable(cacheNames = "captures", key = "#userId")` con 15
minutos de vigencia. Ninguna escritura la invalida, así que tras `POST /captures/{id}/identify` el
historial propio puede seguir sin mostrar la captura recién creada. La caché de `ranking` sí se limpia
(`ScoreServiceImpl.updateScore` tiene `@CacheEvict`), lo que hace la inconsistencia más visible: el
ranking sube y el historial no.

### 4.3 `media` — Editar o borrar un usuario no evicta nada

`UserServiceImpl.putUpdate`, `patchUpdate` y `delete` (`UserServiceImpl.java:68-137`) mutan nombre,
foto, descripción y amistades sin `@CacheEvict`. El ranking y las listas cacheadas siguen mostrando el
estado anterior hasta que expiren.

### 4.4 `baja` — `GET /famous/{id}` no se cachea y recalcula estadísticas globales

`FamousServiceImpl.findById` (`FamousServiceImpl.java:51-60`) va siempre a la base y reutiliza el
agregado de estadísticas de todo el catálogo. Es la lectura más barata de cachear y la única que no lo
está.

### 4.5 `baja` — `ShallowEtagHeaderFilter` recalcula el ETag sobre respuestas ya cacheadas y asíncronas

`HttpCacheConfig.java:9-14` envuelve todas las respuestas, incluidas las listas servidas desde
Caffeine y los `CompletableFuture` de gRPC: el filtro bufferea el cuerpo completo para hashearlo en
cada `GET`. El ahorro de cuerpo es real, el costo de CPU también.

## 5. Servicio de reconocimiento facial (Python y proto)

### 5.1 `alta` — El cliente gRPC no tiene deadline y el servidor no tiene healthcheck

No hay `withDeadlineAfter` en `CaptureServiceImpl` (`CaptureServiceImpl.java:79,135`) ni
`add_health_servicer`/timeouts en `server.py:30-39`. Si el servicio Python se cuelga, el
`CompletableFuture` del controlador queda pendiente y ocupa un hilo del pool hasta que el cliente
corte por su cuenta. `run.sh:416` solo comprueba que el puerto TCP abra, no que el servicio responda.

Qué falta: deadline en el stub con mapeo a `504`, health service en Python y *readiness* real en
`run.sh`.

### 5.2 `alta` — `FACIAL_PORT` se ignora

`run.sh:21,215-229` ofrece `FACIAL_PORT` y espera ese puerto, pero `server.py:34` escucha siempre en
`"[::]:9090"` y el cliente Java apunta fijo a `localhost:9090`
(`CatchThemAllApplication.java:10`). Cambiar la variable rompe el arranque de forma confusa.

Qué falta: pasar el puerto al servidor y al cliente, o eliminar la variable.

### 5.3 `media` — Un solo cursor y un lock global serializan todo

`service.py:19-21,36-48,106-118` comparte un `cursor` de psycopg2 protegido por un `Lock` para todas
las peticiones. Las consultas se serializan y, si la conexión se cae, el cursor queda muerto para
todos los hilos sin reconexión ni pool.

### 5.4 `media` — Umbrales distintos entre capas y escritura oculta de muestras

`service.py:99,109` usa `0.7` para aceptar la identificación y `0.85` para **insertar
automáticamente** un embedding nuevo, mientras Java define `0.8`
(`CaptureServiceImpl.java:41`). La misma "similitud" decide distinto según la capa, y el
auto-aprendizaje de muestras no está documentado en `proto/capture.proto` ni en el README.

Qué falta: constantes nombradas compartidas y documentar (o desactivar) la inserción automática.

### 5.5 `media` — Errores de base sin mapear y fuga de detalle interno

`service.py:86-118` no envuelve las consultas en `try`: un error de psycopg2 cae como `UNKNOWN`.
`compare_embedding` devuelve `0.0` en silencio cuando las dimensiones no coinciden
(`service.py:126-128`), lo que se lee como "no coincide" en vez de "dato corrupto". Y
`service.py:50-53` devuelve el mensaje del driver al cliente
(`"No se pudo guardar el embedding: {e}"`), exponiendo detalles de SQL.

### 5.6 `media` — El modelo se descarga en runtime sin pin

`server.py:9-13` carga `FaceAnalysis(name="buffalo_l")`; la primera ejecución descarga los pesos de
internet sin checksum ni alternativa offline. Un despliegue sin red, o una versión nueva del paquete,
cambia el comportamiento sin que nadie toque el repositorio.

### 5.7 `media` — El proto está duplicado y el código generado se versiona

`proto/capture.proto` y `CatchThemAll/src/main/proto/capture.proto` son copias sin verificación de
igualdad, así que pueden divergir en silencio. En Python se versiona
`FacialRecognition/src/capture_service/generated/*` con la versión de `grpcio-tools` fijada en
`requirements.txt`.

Qué falta: una sola fuente para el proto (o un check de diff) y generar el código en build.

### 5.8 `media` — El servicio Python no tiene tests, lint, Dockerfile ni CI

`FacialRecognition/` solo contiene `requirements.txt` y `src/`. No hay `test_*.py`, `pyproject.toml`
ni `Dockerfile`, así que el servicio que decide identificaciones no tiene ninguna red de seguridad.

### 5.9 `baja` — `FAILED_PRECONDITION` para "la imagen no tiene caras"

`service.py:28-42,57-62` responde `FAILED_PRECONDITION` cuando no detecta una cara, y el cliente Java
lo mapea a `422` por la tabla de `GlobalExceptionHandler.handlePyhtonErrors`. La semántica es
discutible (`INVALID_ARGUMENT` o `NOT_FOUND` encajan mejor) y no está documentada en el proto.

## 6. Frontend

### 6.1 `alta` — `useAsync` borra los datos que ya había cuando falla una recarga

`Frontend/src/lib/useAsync.ts:29-34` guarda `data: null` en la rama de error. Un reintento fallido, o
un refresco de la lista, vacía una lista que el usuario ya estaba viendo; en cambio la rama de
`loading` sí conserva `previous.data`.

### 6.2 `alta` — Un build servido sin proxy deja `/api` huérfano

`vite.config.ts:14-24` define el proxy solo para `vite dev`, y `src/api/client.ts:9` usa
`VITE_API_BASE_URL ?? '/api'`. En `vite preview` o en un estático servido sin reescritura, todas las
llamadas dan `404`.

Qué falta: documentar la reescritura del servidor o exigir `VITE_API_BASE_URL` absoluta en build.

### 6.3 `media` — `expiresIn` se ignora y el refresco es solo reactivo

`TokenResponse.expiresIn` existe en `src/api/types.ts:49`, pero `src/api/client.ts:26-57` refresca
únicamente después de un `401`. El JWT dura 15 minutos, así que cada expiración cuesta una petición
fallida y un reintento visible.

### 6.4 `media` — Un fallo de red al refrescar cierra la sesión

`src/api/client.ts:59-75` limpia los tokens y emite `sessionExpired` ante **cualquier** error de
`refreshAccessToken`, incluido un timeout o estar sin red. Un parpadeo de conexión expulsa al usuario
en lugar de reintentar.

### 6.5 `media` — Las pestañas no se sincronizan

`src/api/tokens.ts` mantiene una caché en memoria y `localStorage` sin escuchar el evento `storage`.
Dos pestañas pueden quedar con tokens distintos, y el logout de una no afecta a la otra hasta el
próximo `401`.

### 6.6 `media` — El avatar no tiene fallback si la foto no carga

`src/components/ui/Avatar.tsx:30-42` renderiza `<img>` sin `onError`: una `photoUrl` caída deja el
icono roto, y el fallback de iniciales solo aparece cuando el campo es nulo. Además esas iniciales
llevan `aria-hidden="true"` (`Avatar.tsx:45-51`), así que un lector de pantalla no anuncia el nombre.

### 6.7 `media` — Con error de validación se pierde el hint para lectores de pantalla

`src/components/ui/Field.tsx:113,186,238` arma `aria-describedby` con `error ? undefined : hintId`.
Cuando hay error, el hint ("Mínimo 2 caracteres", por ejemplo) desaparece del árbol accesible en vez
de convivir con el mensaje de error.

### 6.8 `media` — URLs de `localhost` hardcodeadas en la UI

`src/components/layout/Footer.tsx:24` enlaza a `http://localhost:8080/swagger-ui.html`,
`src/api/errors.ts:51` menciona `localhost:8080` en un mensaje de error y
`src/pages/capture/CapturePage.tsx:166` muestra `localhost:5173`. En cualquier despliegue son enlaces
y textos falsos.

### 6.9 `media` — La búsqueda de famosos dispara hasta cinco peticiones

`src/api/endpoints.ts:50-84` compensa la clave de caché del backend: si la respuesta viene vacía,
pide las cuatro categorías en paralelo. Sin `AbortSignal`, cambiar de filtro deja respuestas viejas en
vuelo que compiten por el estado.

### 6.10 `media` — Las listas no paginan ni virtualizan

`src/api/endpoints.ts:53,79,106,113` no envía parámetros de paginación y las páginas renderizan la
colección completa (`PokedexPage.tsx:155-159`, `RankingPage.tsx:69-99`, `MyPokedexPage.tsx:91-96`,
`FriendsPage.tsx:200-210`). `CapturePage.tsx:340` sí limita a 40, pero solo en cliente.

### 6.11 `media` — No hay code-splitting

`src/App.tsx:1-14` importa las doce páginas de forma estática: todo el bundle inicial incluye las
páginas que el usuario quizá nunca abra.

### 6.12 `baja` — Los tipos fusionan las vistas `Basic` y `Full`

`src/api/types.ts:25-34` define un único `UserResponse` con `description?` opcional, mientras el
contrato tiene `UserResponse_Basic` (sin `description`) y `UserResponse_Full`. TypeScript permite leer
`description` de una respuesta básica y no avisa.

### 6.13 `baja` — Código muerto y `description` sin `trim`

`usersApi.getFull` y `capturesApi.mineById` (`src/api/endpoints.ts:87-91,117-121`) no tienen
importadores, y `countErrors` (`src/lib/validation.ts:51-56`) tampoco. En
`src/pages/profile/EditProfileModal.tsx:117-121` se envía `description` sin `trim` mientras que
`name` y `photoUrl` sí se recortan.

### 6.14 `media` — El frontend no tiene ningún test

`Frontend/package.json:6-13` solo define `dev`, `build`, `lint` y `preview`: no hay `test` ni
dependencias de testing. La única verificación automatizada es `tsc -b` y `oxlint`.

### 6.15 `baja` — Regiones vivas ruidosas y esqueletos mudos

`FriendsPage.tsx:138,157` y `RankingPage.tsx:37-60` envuelven listas enteras en `aria-live="polite"`,
así que cada tecla re-anuncia todo; y `src/components/ui/Feedback.tsx:24` marca `LoadingGrid` como
`aria-hidden` sin `role="status"`, así que las listas no anuncian que están cargando.

## 7. Datos de ejemplo y scripts

### 7.1 `alta` — El seed no puede iniciar sesión

`script.sql:11-20` inserta `password_hash='BCRYPT_HASH'` como literal en los diez usuarios. No es un
hash bcrypt válido, así que ninguno de los usuarios de ejemplo puede autenticarse y todo el trabajo
manual de prueba arranca registrando cuentas nuevas.

Qué falta: hashes reales de desarrollo, o documentar que el seed requiere `POST /auth/register`.

### 7.2 `media` — `pokedex_number` duplicado en el seed

`script.sql` inserta 23 famosos y repite los números `6`, `7` y `8` (Izan, Iago y Brad Pitt ocupan
números ya usados). Como la entidad no declara unicidad, la base lo acepta y el orden de la Pokédex
queda ambiguo.

Qué falta: renumerar `21`, `22`, `23`.

### 7.3 `media` — Todo el seed tiene `photo_url` en `NULL`

`script.sql:11-20` (usuarios) y las capturas dejan la foto vacía, así que el seed no ejercita el camino
de las fotos de perfil que el frontend ya muestra.

### 7.4 `media` — No hay usuario administrador ni roles

`script.sql` no incluye columna de rol ni usuario admin, mientras la rama `feat/admin-famous-upload`
(y su guard de credenciales básicas) asume administración. Sin seed admin no se puede probar ese
camino.

### 7.5 `baja` — El seed no es determinista ni re-ejecutable

`script.sql` usa `NOW() - INTERVAL` para las capturas y `INSERT` sin `ON CONFLICT`, así que cada carga
genera timestamps distintos y la segunda ejecución falla por clave primaria duplicada.

### 7.6 `media` — `cargar_fotos.sh` no coincide con el contrato actual

`cargar_fotos.sh:3-4` usa `DIRECTORIO="./fotos de prueba"` y
`API="http://localhost:8080/captures/create"` fijos, y manda
`data={"name":...};type=application/json`, mientras `run.sh:275-278` usa
`--form-string "data=${name}"` con `Content-Type` de formulario. Son dos contratos distintos para el
mismo endpoint, y el script ignora `BACKEND_PORT`.

### 7.7 `media` — `run.sh` aborta todo el entorno por una foto

`run.sh:275-281` llama a `fail` dentro del bucle de carga de muestras: si una cara no se detecta, se
caen API, frontend y servicio facial juntos en lugar de reportar esa foto y seguir.

### 7.8 `media` — `run.sh` reutiliza un proceso facial viejo sin verificarlo

`run.sh:216-220` asume que si el puerto está ocupado el servicio existente sirve. Un binario viejo, con
otro modelo u otra base, se reutiliza sin aviso y enmascara el bug que se está probando.

### 7.9 `media` — `docker-compose.yaml` sin healthcheck y con credenciales en claro

`CatchThemAll/docker-compose.yaml:1-12` no declara `healthcheck` ni `restart`, publica
`7777:5432` fijo y repite usuario y contraseña en claro. `run.sh` compensa con un polling manual de 60
segundos en vez de `depends_on: condition: service_healthy`.

### 7.10 `baja` — `run.sh` instala dependencias sin lock

`run.sh:369-372` ejecuta `npm install` en vez de `npm ci`, así que dos arranques con el mismo commit
pueden resolver versiones distintas.

### 7.11 `media` — `.gitignore` incompleto y `.idea/` versionado

`.gitignore` solo cubre `.run/`, `private/`, el `.venv` de Python y `__pycache__`. No incluye
`CatchThemAll/target/`, `.idea/`, `.vscode/`, `*.log` ni `.DS_Store`, y hay siete archivos de `.idea/`
versionados.

### 7.12 `baja` — Bytecode de Python versionado

Hay seis archivos `.pyc` versionados bajo `FacialRecognition/src/capture_service/**/__pycache__/`,
incluido el commit `e1376e7` ("meaningless archives") que solo actualiza binarios compilados. Deberían
salir del control de versiones: `.gitignore` ya excluye `__pycache__/` y `*.py[cod]`, pero los que ya
están trackeados no se destrackean solos.

## 8. Proceso, documentación y CI

### 8.1 `alta` — No hay CI ni tests en todo el repositorio

No existe `.github/` ni ningún workflow, `CatchThemAll/` no tiene `src/test` ni
`spring-boot-starter-test`, el frontend no tiene script de test y el servicio Python no tiene
directorio de tests. La única verificación automatizada posible hoy es `./mvnw verify` (que compila y
regenera el OpenAPI) más `tsc -b` y `oxlint`.

Qué falta: un pipeline mínimo que corra esos tres comandos y, al menos, tests de contrato para los
guards de propiedad.

### 8.2 `media` — `docs/openapi.json` se genera a mano contra H2

`application-openapi.properties:6-18` levanta H2 en memoria y apunta gRPC a `localhost:19090`, con lo
que el documento se produce sin Postgres/pgvector ni servicio facial real. El artefacto se regenera
solo cuando alguien ejecuta `./mvnw verify`, así que puede quedar desactualizado sin que nadie lo note
(ver 8.1).

### 8.3 `baja` — `main` lleva un commit sin revisar y una revisión que no cerró

El commit `78a07c0` (endurecimiento de los `@Value`) se mergeó sin pasar por revisión. La revisión
anterior de la rama cerró como `escalated` con un hallazgo severo (`R3-001`) cuyo texto nunca se
expuso: solo se sabe que era de la lente de confiabilidad y que la causalidad quedó indeterminada.

Qué falta: decidir si ese estado se acepta o si se re-revisa el rango `51ee101..78a07c0` cuando se
abra la rama de errores, que es donde se toca `CacheConfig` de todos modos.
