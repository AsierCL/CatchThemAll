import os
from concurrent import futures

import grpc
import psycopg2
from psycopg2.pool import ThreadedConnectionPool
from insightface.app import FaceAnalysis
from dotenv import load_dotenv
from grpc_health.v1 import health, health_pb2, health_pb2_grpc

from .generated import capture_pb2_grpc
from .service import CaptureService, pooled_connection

MAX_MESSAGE_SIZE = 10 * 1024 * 1024
DEFAULT_FACIAL_PORT = "9090"
DB_POOL_MIN_CONNECTIONS = 1
DB_POOL_MAX_CONNECTIONS = 10

# Sin estas variables no hay forma de conectar a Supabase: se validan al
# arrancar para morir con un mensaje claro y no con el stacktrace críptico
# de psycopg2.
REQUIRED_DB_VARS = (
    "SUPABASE_DB_HOST",
    "SUPABASE_DB_PORT",
    "SUPABASE_DB_NAME",
    "SUPABASE_DB_USER",
    "SUPABASE_DB_PASSWORD",
)

load_dotenv()


def db_config():
    """Devuelve los datos de conexión o muere con un mensaje claro."""
    missing = [name for name in REQUIRED_DB_VARS if not os.getenv(name)]
    if missing:
        raise SystemExit(
            "Faltan variables de entorno obligatorias: "
            + ", ".join(missing)
            + ". Definilas en el entorno o en FacialRecognition/.env "
            "(ver FacialRecognition/.env.example)."
        )
    return {
        "host": os.environ["SUPABASE_DB_HOST"],
        "port": os.environ["SUPABASE_DB_PORT"],
        "dbname": os.environ["SUPABASE_DB_NAME"],
        "user": os.environ["SUPABASE_DB_USER"],
        "password": os.environ["SUPABASE_DB_PASSWORD"],
        # El .env define SUPABASE_DB_SSLMODE; antes estaba fijado en
        # "require" y la variable se ignoraba.
        "sslmode": os.getenv("SUPABASE_DB_SSLMODE", "require"),
    }


def init_schema(pool):
    """Crea la extensión pgvector, la tabla y el índice si no existen."""
    # La extensión tiene que existir antes de que el servicio registre el
    # tipo `vector` en cada conexión del pool; si no, register_vector falla
    # con "vector type not found".
    with pooled_connection(pool) as conn:
        with conn.cursor() as cursor:
            cursor.execute("CREATE EXTENSION IF NOT EXISTS vector")

    with pooled_connection(pool) as conn:
        with conn.cursor() as cursor:
            cursor.execute("""
                CREATE TABLE IF NOT EXISTS face_embeddings (
                    id SERIAL PRIMARY KEY,
                    name TEXT NOT NULL,
                    embedding VECTOR(512)
                )
            """)
            cursor.execute("""
                CREATE INDEX IF NOT EXISTS face_embeddings_name_idx
                ON face_embeddings (name)
            """)


def server():
    # Falla rápido si falta el .env, antes de cargar el modelo.
    config = db_config()

    app = FaceAnalysis(
            name="buffalo_l",
            providers=["CPUExecutionProvider"]
        )
    app.prepare(ctx_id=-1, det_size=(640, 640))

    # Pool de conexiones en lugar de una única conexión+cursor compartidas
    # con un lock: cada petición pide una conexión y la devuelve.
    try:
        pool = ThreadedConnectionPool(
            minconn=DB_POOL_MIN_CONNECTIONS,
            maxconn=DB_POOL_MAX_CONNECTIONS,
            connect_timeout=5,
            **config,
        )
    except psycopg2.Error as e:
        raise SystemExit(f"No se pudo conectar a Supabase: {e}")

    init_schema(pool)

    server = grpc.server(futures.ThreadPoolExecutor(max_workers=10),
                         options=[
                             ("grpc.max_receive_message_length", MAX_MESSAGE_SIZE),
                         ])
    capture_pb2_grpc.add_CaptureServiceServicer_to_server(
        CaptureService(app, pool),
        server,
    )

    # Healthcheck estándar de gRPC (grpc.health.v1) en el MISMO servidor y
    # puerto que el negocio, para que run.sh y la API puedan comprobar el
    # estado sin lanzar un RPC de negocio.
    health_servicer = health.HealthServicer()
    health_pb2_grpc.add_HealthServicer_to_server(health_servicer, server)
    # Estado global del servidor (service "") y del servicio de capturas;
    # si no se fija, un check de "CaptureService" respondería NOT_FOUND.
    health_servicer.set(health.OVERALL_HEALTH,
                        health_pb2.HealthCheckResponse.SERVING)
    health_servicer.set("CaptureService",
                        health_pb2.HealthCheckResponse.SERVING)

    # run.sh ofrece FACIAL_PORT; antes el puerto estaba fijado en 9090 y la
    # variable se ignoraba.
    listen_addr = f"[::]:{os.getenv('FACIAL_PORT', DEFAULT_FACIAL_PORT)}"
    try:
        bound_port = server.add_insecure_port(listen_addr)
    except RuntimeError as e:
        # grpcio moderno lanza RuntimeError si no puede escuchar (puerto de
        # FACIAL_PORT inválido u ocupado); sin esto el arranque muere con
        # un stacktrace críptico.
        raise SystemExit(
            f"No se pudo escuchar en {listen_addr}: revisa FACIAL_PORT. ({e})"
        ) from e
    if bound_port == 0:
        # Las versiones viejas de grpcio devuelven 0 en vez de lanzar.
        raise SystemExit(
            f"No se pudo escuchar en {listen_addr}: revisa FACIAL_PORT."
        )
    print(f"Starting server on {listen_addr}", flush=True)
    server.start()
    try:
        server.wait_for_termination()
    finally:
        pool.closeall()

if __name__ == "__main__":
    server()
