FROM python:3.12-slim
WORKDIR /app
ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1
COPY requirements.txt ./
RUN pip install -r requirements.txt
COPY src ./src
# Estado (contas, reservas, transacoes) e logs ficam num volume: sobrevivem a
# recriacao do container.
ENV DATA_DIR=/dados
VOLUME /dados
CMD ["python", "-m", "src.main"]
