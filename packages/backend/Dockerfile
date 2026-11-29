FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8000

WORKDIR /app

COPY pyproject.toml alembic.ini ./
COPY app ./app
COPY migrations ./migrations
COPY scripts ./scripts
COPY seed ./seed
COPY --from=retrieval / /opt/retrieval

# PyPI 镜像可在 .env 的 PYPI_INDEX 中配置（见 .env.example）
ARG PYPI_INDEX=https://pypi.org/simple
RUN pip install --no-cache-dir --index-url "${PYPI_INDEX}" /opt/retrieval . \
    && addgroup --system xiaoyi \
    && adduser --system --ingroup xiaoyi xiaoyi \
    && mkdir -p /app/data \
    && chown -R xiaoyi:xiaoyi /app/data

USER xiaoyi

EXPOSE 8000
VOLUME ["/app/data"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD python -c "import os, urllib.request; urllib.request.urlopen('http://127.0.0.1:' + os.getenv('PORT', '8000') + '/ready', timeout=3)"

# 启动顺序：先迁移数据库，再启动应用；应用侧 DB_AUTO_UPGRADE=false 只校验版本。
# exec 让 uvicorn 替换 sh 成为容器主进程，docker stop 发出的 SIGTERM 才能让它正常退出。
CMD ["sh", "-c", "python -m app.cli deploy && DB_AUTO_UPGRADE=false exec python -m uvicorn app.main:app --host 0.0.0.0 --port ${PORT:-8000}"]
