# Multi-arch manifest index digest for python:3.12-slim (linux/amd64 + linux/arm64)
FROM python:3.15-slim@sha256:08a4c22c92b79ec821a7ad49768480039ee5b7accac3955228e75366e30abc8e

WORKDIR /app
COPY requirements.txt .
RUN pip install --require-hashes --no-cache-dir -r requirements.txt \
    && useradd --create-home --shell /usr/sbin/nologin appuser

COPY main.py .
USER appuser

ENV PYTHONUNBUFFERED=1
# Must use 'exec' so uvicorn becomes PID 1 and handles SIGTERM immediately on scale-down
# (without exec, /bin/sh ignores SIGTERM and Cloud Run bills 10 extra seconds until SIGKILL)
CMD ["sh", "-c", "exec uvicorn main:app --host 0.0.0.0 --port ${PORT:-8080}"]
