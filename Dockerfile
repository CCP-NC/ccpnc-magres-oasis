# syntax=docker/dockerfile:1

# Comments are provided throughout this file to help you get started.
# If you need more help, visit the Dockerfile reference guide at
# https://docs.docker.com/engine/reference/builder/

ARG PYTHON_VERSION=3.12
ARG UV_VERSION=0.7
ARG JUPYTER_VERSION=2025-04-14

FROM ghcr.io/astral-sh/uv:${UV_VERSION} AS uv_image

FROM python:${PYTHON_VERSION}-slim AS base

# Keeps Python from buffering stdout and stderr to avoid situations where
# the application crashes without emitting any logs due to buffering.
ENV PYTHONUNBUFFERED=1
ENV VIRTUAL_ENV=/opt/venv \
    PATH="/opt/venv/bin:$PATH" \
    UV_LINK_MODE=copy \
    UV_FROZEN=1 \
    UV_PROJECT_ENVIRONMENT=/opt/venv

# Create a non-privileged user.
# See https://docs.docker.com/develop/develop-images/dockerfile_best-practices/#user
ARG UID=1000
RUN adduser \
    --disabled-password \
    --gecos "" \
    --home "/nonexistent" \
    --shell "/sbin/nologin" \
    --no-create-home \
    --uid "${UID}" \
    nomad


# Final stage to create the runnable image with minimal size
FROM base AS base_final

WORKDIR /app

RUN apt-get update \
 && apt-get install --yes --quiet --no-install-recommends \
       libgomp1 \
       libmagic1 \
       curl \
       zip \
       unzip \
       # clean cache and logs
       && rm -rf /var/lib/apt/lists/* /var/log/* /var/tmp/* ~/.npm

# Activate the virtualenv in the container
# See here for more information:
# https://pythonspeed.com/articles/multi-stage-docker-python/
ENV PATH="/opt/venv/bin:$PATH"


FROM base AS builder

# Prevents Python from writing pyc files.
ENV PYTHONDONTWRITEBYTECODE=1

ENV RUNTIME=docker

WORKDIR /app

RUN apt-get update \
 && apt-get install --yes --quiet --no-install-recommends \
      libgomp1 \
      libmagic1 \
      file \
      gcc \
      build-essential \
      curl \
      zip \
      unzip \
      git \
 && rm -rf /var/lib/apt/lists/*

# Install UV
COPY --from=uv_image /uv /bin/uv

RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=source=.git,target=.git,type=bind \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    uv sync --extra plugins

# TEMPORARY: nomad-lab's suggestion-indexing code silently drops autocomplete
# data for any quantity reached through a reference field (authors.name,
# datasets.dataset_name, writers.name, viewers.name, main_author.name) -
# section.m_path() reports the referenced object's own path instead of the
# path it was reached through, so the suggestion value gets written to a
# bogus top-level key instead of nested where Elasticsearch expects it.
# Remove this once nomad-lab ships a fix.
RUN python3 <<'PY'
import pathlib, sysconfig

target = pathlib.Path(sysconfig.get_paths()['purelib']) / 'nomad/metainfo/elasticsearch_extension.py'

original = "                        section_path = section.m_path()[len(root.m_path()) :]\n"
patch = (
    original
    + "                        if not section_path or section_path == '/':\n"
    + "                            path_parts = path.rsplit('/', 1)\n"
    + "                            if len(path_parts) == 2 and path_parts[1] == quantity.name:\n"
    + "                                section_path = path_parts[0]\n"
    + "                            else:\n"
    + "                                section_path = path\n"
)

text = target.read_text()
count = text.count(original)
assert count == 1, (
    f"Expected exactly 1 occurrence of the target line in {target}, found {count}. "
    "nomad-lab's elasticsearch_extension.py has likely changed - update or drop this patch."
)
target.write_text(text.replace(original, patch, 1))
print(f"Patched {target}")
PY

# TEMPORARY: nomad-lab 2.0.1 builds nested aggregations without filtering nested
# sub-documents by active nested query clauses, so histograms over nested fields
# (e.g. results.properties.spectroscopic.nmr_sites) mix values from all sites in
# matching entries rather than only the sites matching the active element/range.
# Remove once nomad-lab ships an upstream fix.
RUN python3 <<'PY'
import pathlib, sysconfig

target = pathlib.Path(sysconfig.get_paths()['purelib']) / 'nomad/search.py'
text = target.read_text()

replacements = [
    (
        "def _api_to_es_aggregation(\n"
        "    es_search: Search,\n"
        "    name: str,\n"
        "    agg: AggregationBase,\n"
        "    post_agg_query: models.Query,\n"
        "    create_es_query: Callable[[models.Query], EsQuery],\n"
        ") -> None:\n",
        "def _extract_nested_subqueries(query: models.Query | None, nested_key: str) -> list[models.Query]:\n"
        "    \"\"\"Return inner queries from `models.Nested` clauses targeting `nested_key`.\"\"\"\n"
        "    if query is None:\n"
        "        return []\n"
        "    if isinstance(query, models.Nested):\n"
        "        if query.prefix == nested_key:\n"
        "            return [query.query]\n"
        "        return []\n"
        "    if isinstance(query, models.And):\n"
        "        results: list[models.Query] = []\n"
        "        for sub in query.op:\n"
        "            results.extend(_extract_nested_subqueries(sub, nested_key))\n"
        "        return results\n"
        "    return []\n"
        "\n"
        "\n"
        "def _api_to_es_aggregation(\n"
        "    es_search: Search,\n"
        "    name: str,\n"
        "    agg: AggregationBase,\n"
        "    post_agg_query: models.Query,\n"
        "    create_es_query: Callable[[models.Query], EsQuery],\n"
        "    normalized_query: models.Query | None = None,\n"
        ") -> None:\n",
    ),
    (
        "            es_aggs = es_aggs.bucket(f'nested_agg:{name}', 'nested', path=nested_key)\n"
        "            longest_nested_key = nested_key\n"
        "            is_nested = True\n",
        "            es_aggs = es_aggs.bucket(f'nested_agg:{name}', 'nested', path=nested_key)\n"
        "            longest_nested_key = nested_key\n"
        "            is_nested = True\n"
        "            nested_subqueries = _extract_nested_subqueries(normalized_query, nested_key)\n"
        "            if nested_subqueries:\n"
        "                if '__group_' in name and name.rsplit('__group_', 1)[1].isdigit():\n"
        "                    group_idx = int(name.rsplit('__group_', 1)[1])\n"
        "                    inner_query: models.Query | None = (\n"
        "                        nested_subqueries[group_idx]\n"
        "                        if group_idx < len(nested_subqueries)\n"
        "                        else None\n"
        "                    )\n"
        "                else:\n"
        "                    inner_query = (\n"
        "                        nested_subqueries[0]\n"
        "                        if len(nested_subqueries) == 1\n"
        "                        else models.Or(**{'or': nested_subqueries})\n"
        "                    )\n"
        "                if inner_query is not None:\n"
        "                    if agg.exclude_from_search:\n"
        "                        inner_query = remove_quantity_from_query(\n"
        "                            inner_query, agg.quantity, prefix=nested_key\n"
        "                        )\n"
        "                    if not isinstance(inner_query, models.Empty):\n"
        "                        nested_es_filter = _api_to_es_query(inner_query, prefix=nested_key)\n"
        "                        if nested_es_filter != Q('match_all'):\n"
        "                            es_aggs = es_aggs.bucket(\n"
        "                                f'nested_agg:{name}:nested_filter',\n"
        "                                A('filter', filter=nested_es_filter),\n"
        "                            )\n",
    ),
    (
        "            es_aggs = es_aggs[f'nested_agg:{name}']\n"
        "            longest_nested_key = nested_key\n",
        "            es_aggs = es_aggs[f'nested_agg:{name}']\n"
        "            if f'nested_agg:{name}:nested_filter' in es_aggs:\n"
        "                es_aggs = es_aggs[f'nested_agg:{name}:nested_filter']\n"
        "            longest_nested_key = nested_key\n",
    ),
    (
        "        _api_to_es_aggregation(\n"
        "            search,\n"
        "            name,\n"
        "            agg,\n"
        "            post_agg_query=post_agg_query,\n"
        "            create_es_query=create_es_query,\n"
        "        )\n",
        "        _api_to_es_aggregation(\n"
        "            search,\n"
        "            name,\n"
        "            agg,\n"
        "            post_agg_query=post_agg_query,\n"
        "            create_es_query=create_es_query,\n"
        "            normalized_query=None if isinstance(query, EsQuery) else cast(Query, query),\n"
        "        )\n",
    ),
]

for old, new in replacements:
    count = text.count(old)
    assert count == 1, f"Expected 1 occurrence of snippet in {target}, found {count}:\n{old[:80]}"
    text = text.replace(old, new, 1)

target.write_text(text)
print(f"Patched {target}")
PY

# TEMPORARY: nomad-gui 2.0.1 builds multi-select download queries with
# {"entry_id": [...]} instead of {"entry_id:any": [...]}. In NOMAD's query
# language a bare list on a scalar field means AND, so selecting 2+ entries
# matches 0 entries and downloads a zip with an empty manifest.json.
# Remove once nomad-gui ships an upstream fix.
RUN python3 <<'PY'
import pathlib, sysconfig

assets_dir = pathlib.Path(sysconfig.get_paths()['purelib']) / 'nomad_gui/apis/static/assets'
matches = list(assets_dir.glob('SearchPage-*.js'))
assert len(matches) == 1, f"Expected 1 SearchPage-*.js bundle in {assets_dir}, found {matches}"
target = matches[0]

original = "E===`all`?w:{entry_id:[...E]}"
patch = 'E===`all`?w:{"entry_id:any":[...E]}'

text = target.read_text()
count = text.count(original)
assert count == 1, (
    f"Expected exactly 1 occurrence of the target snippet in {target}, found {count}. "
    "nomad-gui's SearchPage bundle has likely changed - update or drop this patch."
)
target.write_text(text.replace(original, patch, 1))
print(f"Patched {target}")
PY


COPY scripts ./scripts

FROM builder AS docs

WORKDIR /app

ARG NOMAD_DOCS_REPO=""
ARG NOMAD_DOCS_REPO_REF=""

# Builds custom documentation only if both NOMAD_DOCS_REPO and NOMAD_DOCS_REPO_REF
# are provided. Otherwise /app/built_docs is left empty and the official docs at
# https://docs.nomad-lab.eu are used instead.
RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    set -ex && \
    mkdir -p /app/built_docs && \
    if [ -n "${NOMAD_DOCS_REPO}" ] && [ -n "${NOMAD_DOCS_REPO_REF}" ]; then \
        # Clone the documentation repository and check out the provided ref \
        echo "Cloning from: ${NOMAD_DOCS_REPO}" && \
        git clone "${NOMAD_DOCS_REPO}" docs_repo && cd docs_repo && \
        echo "Checking out provided ref: ${NOMAD_DOCS_REPO_REF}" && \
        git checkout "${NOMAD_DOCS_REPO_REF}" && \
        # Install and build documentation \
        uv pip install . && \
        PYTHONPATH=src uv run --no-sync mkdocs build && \
        # Move built site to final destination \
        mkdir -p /app/built_docs/docs && \
        cp -r site/. /app/built_docs/docs/; \
    else \
        echo "NOMAD_DOCS_REPO and NOMAD_DOCS_REPO_REF not both set. Skipping docs build."; \
    fi

FROM builder AS gpu_action_builder

WORKDIR /app

RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    uv sync --extra plugins --extra gpu-action

FROM builder AS cpu_action_builder

WORKDIR /app

RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    uv sync --extra plugins --extra cpu-action

FROM base_final AS final

ARG PYTHON_VERSION=3.12

COPY --chown=nomad:${UID} --from=builder /opt/venv /opt/venv
COPY configs/nomad.yaml nomad.yaml
COPY pyproject.toml uv.lock /opt/
# Copies the custom docs into static/docs, or nothing if the docs build was skipped
COPY --chown=nomad:${UID} --from=docs /app/built_docs/ /opt/venv/lib/python${PYTHON_VERSION}/site-packages/nomad/app/static/

RUN mkdir -p /app/.volumes/fs \
 && chown -R nomad:${UID} /app \
 && chown -R nomad:${UID} /opt/venv \
 && mkdir nomad \
 && cp /opt/venv/lib/python${PYTHON_VERSION}/site-packages/nomad/jupyterhub_config.py nomad/


USER nomad

# The application ports
EXPOSE 8000
EXPOSE 9000

VOLUME /app/.volumes/fs

FROM final AS cpu_action_final

COPY --chown=nomad:${UID} --from=cpu_action_builder /opt/venv /opt/venv

FROM final AS gpu_action_final

COPY --chown=nomad:${UID} --from=gpu_action_builder /opt/venv /opt/venv


FROM quay.io/jupyter/base-notebook:${JUPYTER_VERSION} AS jupyter_builder

ENV UV_PROJECT_ENVIRONMENT=/opt/conda \
    UV_FROZEN=1

# Fix: https://github.com/hadolint/hadolint/wiki/DL4006
# Fix: https://github.com/koalaman/shellcheck/wiki/SC3014
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

USER root

RUN apt-get update \
 && apt-get install --yes --quiet --no-install-recommends \
      libgomp1 \
      libmagic1 \
      file \
      gcc \
      build-essential \
      curl \
      zip \
      unzip \
      git \
      # clean cache and logs
      && rm -rf /var/lib/apt/lists/* /var/log/* /var/tmp/* ~/.npm

# Switch back to jovyan to avoid accidental container runs as root
USER ${NB_UID}
WORKDIR "${HOME}"

COPY --from=uv_image /uv /bin/uv

RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    # Use inexact to avoid removing pre-installed packages in the environment
    # Use no-install-project to skip installing the current project (`nomad-distribution`)
    uv sync --extra plugins --extra jupyter --no-install-project --inexact


FROM quay.io/jupyter/base-notebook:${JUPYTER_VERSION} AS jupyter
# Fix: https://github.com/hadolint/hadolint/wiki/DL4006
# Fix: https://github.com/koalaman/shellcheck/wiki/SC3014
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

USER root

RUN apt-get update \
 && apt-get install --yes --quiet --no-install-recommends \
      libgomp1 \
      libmagic1 \
      file \
      curl \
      zip \
      unzip \
      git \
      # `nbconvert` dependencies
      # https://nbconvert.readthedocs.io/en/latest/install.html#installing-tex
      texlive-xetex \
      texlive-fonts-recommended \
      texlive-plain-generic \
      # clean cache and logs
      && rm -rf /var/lib/apt/lists/* /var/log/* /var/tmp/* ~/.npm

# Switch back to jovyan to avoid accidental container runs as root
USER ${NB_UID}
WORKDIR "${HOME}"

COPY --from=uv_image /uv /bin/uv

# Replace rather than merge environments to avoid retaining obsolete package files.
USER root
RUN rm -rf /opt/conda
COPY --from=jupyter_builder /opt/conda /opt/conda
USER ${NB_UID}

# Get rid ot the following message when you open a terminal in jupyterlab:
# groups: cannot find name for group ID 11320
RUN touch ${HOME}/.hushlogin
