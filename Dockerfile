FROM python:3.12-slim

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt \
    && useradd --create-home --shell /usr/sbin/nologin appuser

COPY main.py .
USER appuser

ENV PYTHONUNBUFFERED=1
# Must use 'exec' so uvicorn becomes PID 1 and handles SIGTERM immediately on scale-down
# (without exec, /bin/sh ignores SIGTERM and Cloud Run bills 10 extra seconds until SIGKILL)
CMD ["sh", "-c", "exec uvicorn main:app --host 0.0.0.0 --port ${PORT:-8080}"]
