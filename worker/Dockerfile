FROM python:3.12-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY worker /app/worker

ENV TROVE_WORKER_HOST=0.0.0.0 \
    TROVE_WORKER_PORT=8790 \
    TROVE_WORKER_DATA_DIR=/data

VOLUME ["/data"]
EXPOSE 8790

CMD ["python3", "-m", "worker.server"]
