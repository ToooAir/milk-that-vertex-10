# Multi-arch manifest index digest for python:3.12-slim (linux/amd64 + linux/arm64)
FROM python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016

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
