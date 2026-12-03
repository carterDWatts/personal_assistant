FROM python:3.12.12-slim-bookworm
RUN pip install --no-cache-dir numpy==2.4.2 sherpa-onnx==1.13.7 sherpa-onnx-core==1.13.7 starlette==1.10.0 uvicorn==0.55.0
ENV HOME=/opt/watch PYTHONDONTWRITEBYTECODE=1
WORKDIR /app
COPY engine/voice/final_models.py engine/voice/final_models.py
RUN python -m engine.voice.final_models
COPY engine/voice/models.py engine/voice/models.py
RUN python -m engine.voice.models
COPY engine/voice/recognize.py engine/voice/watch_asr.py engine/voice/
USER 65534:65534
CMD ["python","-m","uvicorn","engine.voice.watch_asr:app","--host","0.0.0.0","--port","8080","--no-access-log"]
