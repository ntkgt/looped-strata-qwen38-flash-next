# strata-quality eval image: python:3.11 (NOT 3.14 - evalplus/datasets-old need it)
# + the dataset code-exec sandbox. Build once via run_quality.sh.
FROM python:3.11-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates git \
 && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir --disable-pip-version-check \
      "datasets==2.20.0" evalplus fire numpy
ENV PYTHONUNBUFFERED=1 HF_HUB_ENABLE_HF_TRANSFER=0
WORKDIR /work
