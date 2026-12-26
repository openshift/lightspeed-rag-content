ARG BYOK_TOOL_IMAGE=registry.redhat.io/openshift-lightspeed-tech-preview/lightspeed-rag-tool-rhel9:latest
# TOOL_BASE_IMAGE: RHOAI image the tool itself is built from (build-time only;
# never used by the customer's output image).
ARG TOOL_BASE_IMAGE=quay.io/aipcc/base-images/cpu-el9.8:3.6.0-1797611097
# UBI_BASE_IMAGE: base of the customer's vector-database output image. The
# default matches Containerfile.output; customers can override it at runtime
# through the environment.
ARG UBI_BASE_IMAGE=registry.access.redhat.com/ubi9/ubi:latest
ARG HERMETIC=false

# Trim RHOAI base content the BYOK tool does not use — PROJ cartographic
# datasets, the gcc-toolset-14 parallel toolchain, and software GL drivers,
# roughly 1 GiB installed — and flatten to a single layer so the removed bytes
# do not stay in the base layer. dnf also removes packages that depend on the named
# groups (e.g. the PROJ and GDAL libraries, FFmpeg components, and GL-related
# libraries) — intentional, since nothing else in the image requires them.
# The removal is a no-op on bases without those packages.
FROM ${TOOL_BASE_IMAGE} AS rhoai-base
USER 0
RUN set -eu; \
    if rpm -q proj-data >/dev/null 2>&1; then \
        dnf remove -y --setopt=clean_requirements_on_remove=False \
            "proj-data*" "gcc-toolset*" mesa-dri-drivers ; \
        dnf clean all ; \
    fi ; \
    # Preload jemalloc via /etc/ld.so.preload only where it exists (the RHOAI \
    # base); developer UBI bases lack it and ENV LD_PRELOAD would warn. \
    if [ -f /usr/lib64/libjemalloc.so.2 ]; then \
        printf '/usr/lib64/libjemalloc.so.2\n' > /etc/ld.so.preload ; \
    fi

FROM scratch AS rhoai-flat
COPY --from=rhoai-base / /
# FROM scratch drops the base image config. Mirror the RHOAI cpu-el9.8
# environment and user minus the removed gcc-toolset paths (this matches the
# cpu:3.5 base the tool shipped on previously).
ENV container=oci \
    PYTHON=python3.12 \
    MPI_HOME=/usr/lib64/openmpi \
    APP_ROOT=/opt/app-root \
    HOME=/opt/app-root/src \
    PATH=/opt/app-root/src/bin:/opt/app-root/src/.local/bin:/opt/app-root/bin:/usr/local/sbin:/usr/local/bin:/usr/lib64/openmpi/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    VIRTUAL_ENV=/opt/app-root \
    PIP_NO_CACHE_DIR=off \
    UV_NO_CACHE=true \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONIOENCODING=utf-8 \
    LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8 \
    PS1="(app-root) \w$ " \
    NEMO_TELEMETRY_ENABLED=false \
    CNB_USER_ID=1001 \
    CNB_GROUP_ID=0 \
    PIP_CONFIG_FILE=/opt/app-root/pip.conf
# Restore the base image labels that FROM scratch drops (keep in sync
# with the pinned base image; product stages below override their own).
# Source-revision metadata (vcs-ref, org.opencontainers.image.revision,
# git.commit, git.url, build-date) is deliberately NOT restored: those
# belong to the upstream wheels repo, and the Konflux build stamps the
# product's own revision and build date on release images.
LABEL authoritative-source-url="registry.redhat.io" \
      com.redhat.aiplatform.accelerator="cpu" \
      com.redhat.aiplatform.base_image="registry.redhat.io/rhel9-8-els/rhel:9.8-1795196789" \
      com.redhat.aiplatform.index_url="https://packages.redhat.com/api/pypi/public-rhai/rhoai/3.6/cpu-ubi9/simple/" \
      com.redhat.aiplatform.index_version="3.6" \
      com.redhat.aiplatform.legacy_image_version="3.6.0" \
      com.redhat.aiplatform.python="3.12" \
      com.redhat.aiplatform.repo_version="3.7" \
      com.redhat.component="rhai/base-image-cpu-rhel9-container" \
      com.redhat.license_terms="https://www.redhat.com/en/about/eulas#RHELAI" \
      cpe="cpe:/a:redhat:openshift_ai:3.6::el9" \
      description="Red Hat AI Base Image for CPU with index cpu-ubi9, Python 3.12, and AI repo 3.7" \
      distribution-scope="authoritative-source-only" \
      io.k8s.description="Red Hat AI Base Image for CPU with index cpu-ubi9, Python 3.12, and AI repo 3.7" \
      io.k8s.display-name="Red Hat AI Base Image for CPU" \
      io.openshift.tags="rhel9 cpu rhai/base-image-cpu-rhel9" \
      maintainer="Red Hat, Inc." \
      name="rhai/base-image-cpu-rhel9" \
      release="1797591642" \
      summary="Red Hat AI Base Image for CPU" \
      url="https://gitlab.com/redhat/rhel-ai/wheels/fondue" \
      vendor="Red Hat, Inc." \
      version="9.8"
USER 1001:0
WORKDIR /opt/app-root

FROM rhoai-flat
ARG LOG_LEVEL=info
ARG OUT_IMAGE_TAG=byok-image
ARG VECTOR_DB_INDEX=vector_db_index
ARG BYOK_TOOL_IMAGE
ARG UBI_BASE_IMAGE
ARG HERMETIC
USER 0
RUN dnf install -y buildah python3.12-pip zlib-devel libjpeg-turbo-devel && dnf update -y --nodocs && dnf clean all

WORKDIR /workdir

# CPU lockfiles from the repo root; regenerate with make bump.
COPY \
    requirements.hashes.wheel.txt \
    requirements.hashes.source.txt \
    requirements.hashes.wheel.pypi.txt \
    requirements-build.txt \
    requirements.hermetic.txt \
    pyproject.toml \
    README.md \
    LICENSE \
    /workdir/

# Upgrade pip first (pip==26.1.2 is prefetched in requirements.hermetic.txt).
# cachi2.env sets PIP_FIND_LINKS so the upgrade resolves from the prefetch cache in hermetic builds.
RUN python3.12 -m pip install --upgrade pip && \
    if [ -f /cachi2/cachi2.env ]; then \
        . /cachi2/cachi2.env && \
        python3.12 -m pip install --no-cache-dir --no-deps --ignore-installed \
            --no-index --find-links "${PIP_FIND_LINKS}" \
            -r requirements.hashes.wheel.txt \
            -r requirements.hashes.source.txt \
            -r requirements.hashes.wheel.pypi.txt; \
    else \
        python3.12 -m pip install --no-cache-dir -e ".[cpu]"; \
    fi
RUN NLTK_CACHE=$(python3.12 -c \
      "from pathlib import Path; import llama_index.core; print(Path(llama_index.core.__file__).parent / '_static' / 'nltk_cache')") && \
    test -d "$NLTK_CACHE" && ln -sfn "$NLTK_CACHE" /root/nltk_data

COPY embeddings_model ./embeddings_model
RUN cat embeddings_model/model.safetensors.tar.gz.* | \
      tar xzf - --no-same-owner -C embeddings_model || \
      { echo "ERROR: failed to extract model.safetensors from chunks"; exit 1; } && \
    rm -f embeddings_model/model.safetensors.tar.gz.* && \
    python3.12 -c \
      "import safetensors; safetensors.safe_open('embeddings_model/model.safetensors', framework='pt'); print('OK: model.safetensors')" || \
    { echo "ERROR: corrupt safetensors file"; exit 1; }
COPY byok/generate_embeddings_tool.py byok/Containerfile.output ./

# this directory is checked by ecosystem-cert-preflight-checks task in Konflux
RUN mkdir /licenses
COPY LICENSE /licenses/

# Labels for enterprise contract
LABEL com.redhat.component=openshift-lightspeed-rag-content
LABEL cpe="cpe:/a:redhat:openshift_lightspeed:2::el9"
LABEL description="Red Hat OpenShift Lightspeed BYO Knowledge Tools"
LABEL distribution-scope=private
LABEL io.k8s.description="Red Hat OpenShift Lightspeed BYO Knowledge Tools"
LABEL io.k8s.display-name="Openshift Lightspeed BYO Knowledge Tools"
LABEL io.openshift.tags="openshift,lightspeed,ai,assistant,rag"
LABEL name="openshift-lightspeed-tech-preview/lightspeed-rag-tool-rhel9"
LABEL release=0.0.1
LABEL url="https://github.com/openshift/lightspeed-rag-content"
LABEL vendor="Red Hat, Inc."
LABEL version=0.0.1
LABEL summary="Red Hat OpenShift Lightspeed BYO Knowledge Tools"
LABEL konflux.additional-tags="latest"

ENV _BUILDAH_STARTED_IN_USERNS=""
ENV BUILDAH_ISOLATION=chroot
ENV OUT_IMAGE_TAG=$OUT_IMAGE_TAG
ENV BYOK_TOOL_IMAGE=$BYOK_TOOL_IMAGE
ENV UBI_BASE_IMAGE=$UBI_BASE_IMAGE
ENV LOG_LEVEL=$LOG_LEVEL
ENV VECTOR_DB_INDEX=$VECTOR_DB_INDEX
CMD buildah --log-level $LOG_LEVEL build --build-arg BYOK_TOOL_IMAGE=$BYOK_TOOL_IMAGE \
    --build-arg UBI_BASE_IMAGE=$UBI_BASE_IMAGE --env VECTOR_DB_INDEX=$VECTOR_DB_INDEX \
    -t $OUT_IMAGE_TAG -f Containerfile.output \
    -v /markdown:/markdown:Z . && rm -f /output/$OUT_IMAGE_TAG.tar && \
    buildah push $OUT_IMAGE_TAG docker-archive:/output/$OUT_IMAGE_TAG.tar
