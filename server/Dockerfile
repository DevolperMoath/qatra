FROM python:3.13-slim
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir "yt-dlp[default,curl-cffi]" deno
WORKDIR /app
COPY server/ windows/src/ui.html ./
RUN useradd -m qatra
USER qatra
ENV PYTHONUNBUFFERED=1 PYTHONUTF8=1
CMD ["python", "app.py"]
