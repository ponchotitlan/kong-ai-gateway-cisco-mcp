# cisco-guard: the hop between Kong and the pyATS MCP server (see app.py).
FROM mirror.gcr.io/python:3.12-slim
ENV PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /srv
COPY requirements.txt .
RUN pip install -r requirements.txt
COPY app.py policy.py approver.py inspector.py redactor.py scan_tools.py policy.yaml ./
RUN useradd --system --uid 10001 guard
USER guard
EXPOSE 8080
CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8080", "--no-access-log"]
