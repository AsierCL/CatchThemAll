"""Servicio gRPC de reconocimiento facial.

Cada operación que toca la base de datos pide su propia conexión al pool
y registra en ella el tipo `vector` de pgvector (el adaptador es por
conexión), así que no hay cursores ni locks compartidos entre peticiones.
"""

import logging
import warnings
from contextlib import contextmanager
from io import BytesIO

import cv2
import grpc
import numpy as np
from PIL import Image, UnidentifiedImageError
from pgvector.psycopg2 import register_vector

from .generated import capture_pb2, capture_pb2_grpc

logger = logging.getLogger(__name__)

MAX_IMAGE_BYTES = 10 * 1024 * 1024  # 10 MiB
MAX_WIDTH = 4096
MAX_HEIGHT = 4096
MAX_PIXELS = 16_000_000

# Mensajes genéricos ante errores de base de datos: al cliente no le llega
# detalle del driver ni del SQL.
DB_QUERY_ERROR_MESSAGE = "No se pudieron consultar los embeddings"
DB_INSERT_ERROR_MESSAGE = "No se pudo guardar el embedding"


@contextmanager
def pooled_connection(pool):
    """Presta una conexión del pool y SIEMPRE la devuelve.

    Commitea la transacción al salir sin error; ante una excepción hace
    rollback y la re-lanza. Devolver es seguro incluso si la conexión
    murió: putconn descarta las conexiones cerradas y normaliza las que
    quedaron dentro de una transacción.
    """
    conn = pool.getconn()
    try:
        yield conn
    except BaseException:
        try:
            conn.rollback()
        except Exception:
            pass
        raise
    else:
        conn.commit()
    finally:
        pool.putconn(conn)


def bytes_to_image(image_bytes, context):

    # 1. Comprobar que la imagen no está vacía
    if not image_bytes:
        context.abort(
            grpc.StatusCode.INVALID_ARGUMENT,
            "La imagen es un campo obligatorio"
        )

    # 2. Comprobar el tamaño de los bytes recibidos
    if len(image_bytes) > MAX_IMAGE_BYTES:
        context.abort(
            grpc.StatusCode.RESOURCE_EXHAUSTED,
            "La imagen supera el tamaño máximo permitido (10 MiB)"
        )

    # 3. Comprobar las dimensiones antes de decodificar
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("error", Image.DecompressionBombWarning)

            with Image.open(BytesIO(image_bytes)) as image:
                width, height = image.size

                if width > MAX_WIDTH or height > MAX_HEIGHT:
                    context.abort(
                        grpc.StatusCode.RESOURCE_EXHAUSTED,
                        "Las dimensiones de la imagen superan el límite permitido"
                    )

                if width * height > MAX_PIXELS:
                    context.abort(
                        grpc.StatusCode.RESOURCE_EXHAUSTED,
                        "La imagen supera el número máximo de píxeles permitido"
                    )

    except (UnidentifiedImageError, OSError,
            Image.DecompressionBombError, Image.DecompressionBombWarning):
        context.abort(
            grpc.StatusCode.INVALID_ARGUMENT,
            "La imagen tiene un formato inválido o está dañada"
        )

    # 4. Decodificar con OpenCV
    image_array = np.frombuffer(image_bytes, dtype=np.uint8)
    image = cv2.imdecode(image_array, cv2.IMREAD_COLOR)

    if image is None:
        context.abort(
            grpc.StatusCode.INVALID_ARGUMENT,
            "La imagen no se pudo decodificar"
        )

    return image


def embedding_to_list(value):
    """pgvector puede devolver `Vector` o `numpy.ndarray` según la versión."""
    if hasattr(value, "to_list"):
        return value.to_list()
    if isinstance(value, np.ndarray):
        return value.tolist()
    return list(value)


class CaptureService(capture_pb2_grpc.CaptureServiceServicer):

    def __init__(self, app, pool):
        self.app = app
        # Pool de conexiones: cada petición pide una conexión, la usa y la
        # devuelve. Antes un único cursor compartido serializaba todas las
        # peticiones con un Lock global.
        self.pool = pool

    def get_embeddings(self, image, context):
        if image is None:
            context.abort(
                grpc.StatusCode.FAILED_PRECONDITION,
                "La imagen es un campo obligatorio"
            )

        faces = self.app.get(image)

        if not faces:
            context.abort(
                grpc.StatusCode.FAILED_PRECONDITION,
                "No hay caras en la foto"
            )

        return [face.normed_embedding for face in faces]

    def create(self, request, context):
        name = (request.name or "").strip()
        if not name:
            context.abort(
                grpc.StatusCode.INVALID_ARGUMENT,
                "El nombre del famoso es obligatorio"
            )

        image = bytes_to_image(request.image, context)
        faces = self.app.get(image)

        if not faces:
            context.abort(
                grpc.StatusCode.FAILED_PRECONDITION,
                "No hay caras en la foto"
            )

        if len(faces) != 1:
            context.abort(
                grpc.StatusCode.FAILED_PRECONDITION,
                "La foto de referencia debe tener una sola cara"
            )

        embedding = faces[0].normed_embedding

        try:
            with pooled_connection(self.pool) as conn:
                register_vector(conn)
                with conn.cursor() as cursor:
                    cursor.execute(
                        """
                        INSERT INTO face_embeddings (name, embedding)
                        VALUES (%s, %s)
                        """,
                        (name, embedding)
                    )
        except Exception:
            # El detalle del error queda en el log del servidor; al cliente
            # le llega un mensaje genérico, sin SQL ni texto del driver.
            logger.exception("No se pudo guardar el embedding de %s", name)
            context.abort(grpc.StatusCode.INTERNAL, DB_INSERT_ERROR_MESSAGE)

        return capture_pb2.CaptureCreationResponse(
            response="Creation successful"
        )

    def identify(self, request, context):
        name = (request.name or "").strip()
        if not name:
            context.abort(
                grpc.StatusCode.INVALID_ARGUMENT,
                "El nombre del famoso es obligatorio"
            )

        image = bytes_to_image(request.image, context)
        embeddings = self.get_embeddings(image, context)
        originals = self.find_embedding(name, context)

        if not originals:
            context.abort(
                grpc.StatusCode.NOT_FOUND,
                "No existen embeddings para este famoso"
            )

        best_similarity = -1.0
        best_embedding = None
        for embedding in embeddings:
            for original in originals:
                similarity = self.compare_embedding(
                    embedding, original, context
                )
                if similarity > best_similarity:
                    best_similarity = similarity
                    best_embedding = embedding

        if best_similarity <= 0.7:
            context.abort(
                grpc.StatusCode.NOT_FOUND,
                "No se ha encontrado coincidencia con este famoso"
            )

        # Si la coincidencia es muy alta, se agrega la foto como nueva muestra.
        if best_similarity >= 0.85 and best_embedding is not None:
            try:
                with pooled_connection(self.pool) as conn:
                    register_vector(conn)
                    with conn.cursor() as cursor:
                        cursor.execute(
                            """
                            INSERT INTO face_embeddings(name, embedding)
                            VALUES (%s, %s)
                            """,
                            (name, best_embedding)
                        )
            except Exception:
                # No se pierde la captura si falla el guardado de la muestra.
                logger.exception(
                    "No se pudo guardar la muestra extra de %s", name
                )

        return capture_pb2.CaptureIdentifyResponse(
            similarity=best_similarity
        )

    def find_embedding(self, name, context):
        """Devuelve los embeddings guardados del famoso o None si no hay.

        Sin el try/except un error de psycopg2 escapa como UNKNOWN y la API
        responde 500.
        """
        try:
            with pooled_connection(self.pool) as conn:
                register_vector(conn)
                with conn.cursor() as cursor:
                    cursor.execute(
                        """
                        SELECT embedding
                        FROM face_embeddings
                        WHERE name = %s
                        """,
                        (name,)
                    )
                    rows = cursor.fetchall()
                if not rows:
                    return None
                return [row[0] for row in rows]
        except Exception:
            logger.exception(
                "No se pudieron consultar los embeddings de %s", name
            )
            context.abort(grpc.StatusCode.INTERNAL, DB_QUERY_ERROR_MESSAGE)

    def compare_embedding(self, embedding, original, context):
        a = np.asarray(embedding, dtype=np.float32).ravel()
        b = np.asarray(embedding_to_list(original), dtype=np.float32).ravel()

        if a.shape != b.shape:
            # Devolver 0.0 en silencio leería el dato corrupto como
            # "no coincide".
            context.abort(
                grpc.StatusCode.INTERNAL,
                f"Embedding con dimensiones inesperadas "
                f"({a.shape[0]} != {b.shape[0]})"
            )

        denominator = np.linalg.norm(a) * np.linalg.norm(b)

        if denominator == 0:
            return 0.0

        similarity = float(np.dot(a, b) / denominator)
        return similarity
