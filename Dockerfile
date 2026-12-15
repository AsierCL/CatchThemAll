# Imagen unica con la API Spring Boot y el servicio de reconocimiento facial (gRPC).
# - La API escucha en $PORT (Render lo inyecta; por defecto 8080).
# - El servicio facial escucha en localhost:9090 dentro del contenedor (la API lo usa
#   con el target `static://localhost:9090` que ya esta en application.properties).
# - El modelo buffalo_l se descarga en el build para no depender de internet al arrancar.

FROM eclipse-temurin:25-jdk AS java-build
WORKDIR /build
COPY CatchThemAll/ ./
RUN chmod +x mvnw && ./mvnw -q -DskipTests package

FROM eclipse-temurin:25-jre

# Python 3 + build-essential/python3-dev para compilar insightface, y las
# librerias que necesita opencv-python (libGL, libglib, libxcb, ...).
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        python3 python3-venv python3-dev build-essential \
        libgl1 libglib2.0-0 libxcb1 libsm6 libxext6 libxrender1 libgomp1 \
    && rm -rf /var/lib/apt/lists/*

ENV VIRTUAL_ENV=/opt/venv
ENV PATH=/opt/venv/bin:$PATH
RUN python3 -m venv /opt/venv

WORKDIR /app
COPY FacialRecognition/requirements.txt ./requirements.txt
RUN pip install --no-cache-dir --upgrade pip \
    && pip install --no-cache-dir cython \
    && pip install --no-cache-dir -r requirements.txt

# Modelo de reconocimiento facial horneado en la imagen (~300 MB).
RUN python -c "from insightface.app import FaceAnalysis; FaceAnalysis(name='buffalo_l')"

COPY FacialRecognition/src ./src
COPY --from=java-build /build/target/CatchThemAll-*.jar /app/app.jar
COPY docker/start.sh /app/start.sh
RUN chmod +x /app/start.sh

ENV PYTHONPATH=/app/src
ENV FACIAL_PORT=9090
ENV PORT=8080
EXPOSE 8080

CMD ["/app/start.sh"]
