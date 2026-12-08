FROM python:3.11-slim
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 HF_HOME=/data/huggingface XDG_DATA_HOME=/data/share XDG_CACHE_HOME=/data/cache
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg libsndfile1 build-essential git && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt && pip install --no-cache-dir nvidia-cublas-cu12 nvidia-cudnn-cu12
COPY app.py .
ENV BATVIA_DATA=/data/jobs BATVIA_DEVICE=cuda LD_LIBRARY_PATH=/usr/local/lib/python3.11/site-packages/nvidia/cublas/lib:/usr/local/lib/python3.11/site-packages/nvidia/cudnn/lib
EXPOSE 8000
CMD ["uvicorn","app:app","--host","0.0.0.0","--port","8000","--workers","1","--no-access-log"]
