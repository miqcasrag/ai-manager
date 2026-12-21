#!/usr/bin/env bash

set -o pipefail

# ============================================================
# ai-manager.sh
#
# A single-file tool to run local AI on this machine with Docker: a
# server that runs the models and a client (the web page you chat in),
# reachable from the home network and from Tailscale. Choose them at
# install:
#
#   Servers   Ollama      chat and code, easiest to manage models
#             llama.cpp   chat and code, lightest
#             LocalAI     all in one: chat, code and image generation
#             KoboldCpp   chat, code and image generation; light
#             ik_llama.cpp  llama.cpp tuned for CPUs, built on this machine
#   Clients   LibreChat   full chat app with accounts (default)
#             Open WebUI  lighter chat app with accounts
#             Built-in    the server's own web page (llama.cpp, LocalAI,
#                         KoboldCpp)
#
# Organized into four sections:
#   server    start/stop/restart, status, logs
#   models    download, remove and test models; memory and CPU settings
#   network   home network and Tailscale access, sign-ups
#   setup     install, update and uninstall
#
# Everything runs in containers named ai-* with its data in ai/ next to
# the script, independent of any other AI service on this machine.
#
# Usage:
#   ./ai-manager.sh                     interactive top-level menu
#   ./ai-manager.sh server  [args...]   -> the server section's commands
#   ./ai-manager.sh models  [args...]   -> the models section's commands
#   ./ai-manager.sh network [args...]   -> the network section's commands
#   ./ai-manager.sh setup   [args...]   -> the setup section's commands
# ============================================================

SCRIPT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The script file itself (symlinks resolved) and the arguments it was
# started with -- used by the self-update to swap the file and re-open it.
SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"
SCRIPT_ARGS=("$@")
APP_DIR="$SCRIPT_DIR/ai"
DATA_DIR="$APP_DIR/data"
COMPOSE_FILE="$APP_DIR/docker-compose.yml"
SETTINGS_FILE="$APP_DIR/manager.conf"
OS_RELEASE_FILE="/etc/os-release"

# --- Servers (all listen on 127.0.0.1 unless their own web page is the
#     client and Home network is on)
OLLAMA_PORT=11435
OLLAMA_IMAGE="docker.io/ollama/ollama:latest"
OLLAMA_CONTAINER="ai-ollama"

LLAMACPP_PORT=8081
LLAMACPP_IMAGE_CPU="ghcr.io/ggml-org/llama.cpp:server"
LLAMACPP_IMAGE_VULKAN="ghcr.io/ggml-org/llama.cpp:server-vulkan"   # Intel, AMD
LLAMACPP_IMAGE_CUDA="ghcr.io/ggml-org/llama.cpp:server-cuda"       # NVIDIA
LLAMACPP_CONTAINER="ai-llamacpp"

LOCALAI_PORT=8080
LOCALAI_IMAGE_CPU="docker.io/localai/localai:latest"
LOCALAI_IMAGE_INTEL="docker.io/localai/localai:latest-gpu-intel"
LOCALAI_IMAGE_AMD="docker.io/localai/localai:latest-gpu-hipblas"
LOCALAI_IMAGE_NVIDIA="docker.io/localai/localai:latest-gpu-nvidia-cuda-12"

OLLAMA_IMAGE_AMD="docker.io/ollama/ollama:rocm"       # NVIDIA uses $OLLAMA_IMAGE
LOCALAI_CONTAINER="ai-localai"
# LocalAI's model gallery read straight from its source, the list this
# script's model names come from (its default index mirror can lag behind).
LOCALAI_GALLERIES='[{"name":"localai","url":"github:mudler/LocalAI/gallery/index.yaml@master"}]'

# One image for every graphics card: CUDA for NVIDIA, Vulkan for AMD and
# Intel, chosen by its launch options.
KOBOLDCPP_PORT=5001
KOBOLDCPP_IMAGE="docker.io/koboldai/koboldcpp:latest"
KOBOLDCPP_CONTAINER="ai-koboldcpp"

# ik_llama.cpp: llama.cpp tuned for CPUs (faster prompts, MoE models,
# its own quantizations). Built here, for this very CPU (its ready-made
# image is built for another machine's CPU), with llama-swap loading
# the model a request names.
IKLLAMA_PORT=8085
IKLLAMA_IMAGE="ai-manager/ik-llama:local"
IKLLAMA_CONTAINER="ai-ikllama"
IKLLAMA_REPO="https://github.com/ikawrakow/ik_llama.cpp.git#main"

# --- Clients
OWUI_IMAGE="ghcr.io/open-webui/open-webui:main"
LC_IMAGE="registry.librechat.ai/librechat-ai/librechat-dev:latest"
MONGO_IMAGE="docker.io/library/mongo:8.0.20"
MEILI_IMAGE="docker.io/getmeili/meilisearch:v1.35.1"

OWUI_PORT_DEFAULT=3000
LC_PORT_DEFAULT=3080
LC_MONGO_PORT=27018
LC_MEILI_PORT=7701

# Web search for agents (optional): SearXNG and, for LibreChat, its MCP
# server. Published on 127.0.0.1 only.
SEARXNG_PORT=8888
SEARXNG_IMAGE="docker.io/searxng/searxng:latest"
MCP_SEARXNG_PORT=8889
MCP_SEARXNG_IMAGE="docker.io/isokoliuk/mcp-searxng:latest"

# Personal agent (optional), reached on Telegram or WhatsApp; its own
# gateway stays inside its container.
ZEROCLAW_PORT=42617
ZEROCLAW_IMAGE="ghcr.io/zeroclaw-labs/zeroclaw:latest"
OPENCLAW_PORT=18789
OPENCLAW_IMAGE="ghcr.io/openclaw/openclaw:latest"
HERMES_IMAGE="docker.io/nousresearch/hermes-agent:latest"
# The agent's only way out: a proxy that refuses private addresses.
AGENT_PROXY_IMAGE="docker.io/ubuntu/squid:latest"

# The chat page and its databases: always Low (they use little CPU,
# and other services come first).
CLIENT_CPU_SHARES=512

# Model catalogue, chosen by use: "server|use|name|download GB|description".
# Within each use, from the most complete to the lightest; the menu marks
# which fit in this machine's RAM and recommends the first that fits.
# MoE models only compute with a small part of the model per word, so
# they are fast on a CPU -- but the whole model must still fit in RAM.
# Names: Ollama's library (ollama), Hugging Face "repo:quant" (llamacpp),
# LocalAI's gallery (localai). KoboldCpp's text models are the llama.cpp
# ones (added below), saved under the file names shown here.
MODEL_USES=(
    "chat|General chat"
    "code|Coding"
    "fast|Fast answers"
    "vision|Images"
)

MODEL_CATALOG=(
    "ollama|chat|qwen3.6:35b-a3b|23|MoE ~3B active, top quality"
    "ollama|chat|qwen3.5:35b|22|MoE ~3B active"
    "ollama|chat|gemma4:26b-a4b-it-qat|16|MoE ~4B active, multilingual"
    "ollama|chat|gpt-oss:20b|14|MoE ~3.6B active, OpenAI"
    "ollama|chat|qwen3.5:9b|6.6|dense, good Spanish"
    "ollama|chat|qwen3.5:4b|3.4|light all-rounder, good Spanish"
    "ollama|chat|qwen3.5:2b|2.7|lighter"
    "ollama|chat|qwen3.5:0.8b|1.2|tiny, basic answers"
    "ollama|code|qwen3-coder:30b|19|MoE ~3B active, best coder"
    "ollama|code|gpt-oss:20b|14|MoE ~3.6B active, reasoning + code"
    "ollama|code|qwen2.5-coder:14b|9.0|dense, slower on CPU"
    "ollama|code|qwen2.5-coder:7b|4.7|dense"
    "ollama|code|qwen2.5-coder:3b|1.9|light"
    "ollama|code|qwen2.5-coder:1.5b|1.0|tiny, completions"
    "ollama|fast|qwen3:30b|19|MoE ~3B active, large but quick"
    "ollama|fast|lfm2:24b|14|MoE 2B active, fast for its size"
    "ollama|fast|granite4:7b-a1b-h|4.2|MoE ~1B active, very fast"
    "ollama|fast|qwen3.5:2b|2.7|small"
    "ollama|fast|granite4:3b-h|1.9|small"
    "ollama|fast|qwen3.5:0.8b|1.2|tiny"
    "ollama|fast|gemma3:1b|0.8|tiny"
    "ollama|vision|gemma4:26b-a4b-it-qat|16|reads pictures, MoE ~4B active"
    "ollama|vision|gemma4:12b-it-qat|7.2|reads pictures, multilingual"
    "ollama|vision|qwen3.5:9b|6.6|reads pictures, good Spanish"
    "ollama|vision|gemma4:e4b-it-qat|6.1|reads pictures, multilingual"
    "ollama|vision|gemma4:e2b-it-qat|4.3|reads pictures, light"
    "ollama|vision|qwen3.5:4b|3.4|reads pictures, good Spanish"

    "llamacpp|chat|ggml-org/gemma-4-26B-A4B-it-GGUF:Q4_0|15|MoE ~4B active, multilingual"
    "llamacpp|chat|ggml-org/gpt-oss-20b-GGUF:mxfp4|14|MoE ~3.6B active, OpenAI"
    "llamacpp|chat|ggml-org/gemma-4-12B-it-GGUF:Q4_0|7.4|dense, multilingual"
    "llamacpp|chat|ibm-granite/granite-4.2-8b-GGUF:Q4_K_M|5.0|dense"
    "llamacpp|chat|MaziyarPanahi/Qwen3-8B-GGUF:Q4_K_M|5.0|dense"
    "llamacpp|chat|ggml-org/gemma-4-E4B-it-GGUF:Q4_0|5.2|light all-rounder, multilingual"
    "llamacpp|chat|MaziyarPanahi/Qwen3-4B-GGUF:Q4_K_M|2.5|light"
    "llamacpp|code|unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF:Q4_K_M|19|MoE ~3B active, best coder"
    "llamacpp|code|ggml-org/gpt-oss-20b-GGUF:mxfp4|14|MoE ~3.6B active, reasoning + code"
    "llamacpp|code|MaziyarPanahi/Qwen3-8B-GGUF:Q4_K_M|5.0|dense"
    "llamacpp|code|MaziyarPanahi/Qwen3-4B-GGUF:Q4_K_M|2.5|light"
    "llamacpp|fast|bartowski/Qwen_Qwen3-30B-A3B-GGUF:Q4_K_M|19|MoE ~3B active, large but quick"
    "llamacpp|fast|ibm-granite/granite-4.2-3b-GGUF:Q4_K_M|2.0|small"
    "llamacpp|fast|MaziyarPanahi/Qwen3-1.7B-GGUF:Q4_K_M|1.1|tiny"
    "llamacpp|vision|ggml-org/gemma-4-26B-A4B-it-GGUF:Q4_0|15|reads pictures, MoE ~4B active"
    "llamacpp|vision|ggml-org/gemma-4-12B-it-GGUF:Q4_0|7.4|reads pictures, multilingual"
    "llamacpp|vision|ggml-org/gemma-4-E4B-it-GGUF:Q4_0|5.2|reads pictures, multilingual"
    "llamacpp|vision|ggml-org/gemma-4-E2B-it-GGUF:Q4_0|3.4|reads pictures, light"

    "localai|chat|qwen3.5-35b-a3b|22|MoE ~3B active, top quality"
    "localai|chat|gemma-4-26b-a4b-it-qat-q4_0|16|MoE ~4B active, multilingual"
    "localai|chat|gpt-oss-20b|14|MoE ~3.6B active, OpenAI"
    "localai|chat|gemma-4-12b-it-qat-q4_0|7.2|dense, multilingual"
    "localai|chat|gemma-4-e4b-it-qat-q4_0|6.1|light all-rounder, multilingual"
    "localai|chat|qwen3-4b|2.5|light"
    "localai|code|qwen3-coder-30b-a3b-instruct|19|MoE ~3B active, best coder"
    "localai|code|gpt-oss-20b|14|MoE ~3.6B active, reasoning + code"
    "localai|code|qwen3-8b|5.0|dense"
    "localai|code|qwen3-4b|2.5|light"
    "localai|fast|qwen3-30b-a3b|19|MoE ~3B active, large but quick"
    "localai|fast|lfm2-24b-a2b|14|MoE 2B active, fast for its size"
    "localai|fast|granite-4.2-3b-q4|2.0|small"
    "localai|fast|qwen3-1.7b|1.1|tiny"
    "localai|vision|flux.2-klein-4b-q8_0-ggml|7.5|creates pictures, best quality (slow on CPU)"
    "localai|vision|Z-Image-Turbo|6.5|creates pictures, photorealistic, few steps"
    "localai|vision|sd-1.5-ggml|1.6|creates pictures, light and quickest"
    "localai|vision|gemma-4-e4b-it-qat-q4_0|6.1|reads pictures, multilingual"
    "koboldcpp|vision|dreamshaperXL_v2_q4_k.gguf|2.8|creates pictures, best quality (SDXL)"
    "koboldcpp|vision|picx_real_q8_0.gguf|1.8|creates pictures, photorealistic"
    "koboldcpp|vision|sdxs-512-tinySDdistilled_Q8_0.gguf|0.7|creates pictures, tiny and quickest"
)

# Where KoboldCpp downloads each catalogue file from: "name|source".
# Text models: Hugging Face "repo:quant"; pictures: "repo/file".
KOBOLDCPP_IMAGE_SOURCES=(
    "dreamshaperXL_v2_q4_k.gguf|koboldcpp/imgmodel/dreamshaperXL_v2_q4_k.gguf"
    "picx_real_q8_0.gguf|koboldcpp/imgmodel/picx_real_q8_0.gguf"
    "sdxs-512-tinySDdistilled_Q8_0.gguf|koboldcpp/imgmodel/sdxs-512-tinySDdistilled_Q8_0.gguf"
)

kcpp_file_name() {
    # $1 = Hugging Face "repo:quant" -> the file name KoboldCpp keeps it
    # under, e.g. MaziyarPanahi/Qwen3-4B-GGUF:Q4_K_M -> Qwen3-4B-Q4_K_M.gguf
    local repo="${1%%:*}" quant="${1##*:}" base
    base="$(sed -E 's/[-_.]gguf$//I' <<< "${repo##*/}")"
    [[ "${base,,}" == *"${quant,,}"* ]] || base="$base-$quant"
    echo "$base.gguf"
}

kcpp_add_text_catalog() {
    # KoboldCpp and ik_llama.cpp run the same GGUF files as llama.cpp:
    # their chat, code and fast models (pictures need other files there).
    local entry srv use name size desc
    KOBOLDCPP_TEXT_SOURCES=()
    for entry in "${MODEL_CATALOG[@]}"; do
        IFS='|' read -r srv use name size desc <<< "$entry"
        [[ "$srv" == "llamacpp" && "$use" != "vision" ]] || continue
        MODEL_CATALOG+=("koboldcpp|$use|$(kcpp_file_name "$name")|$size|$desc")
        MODEL_CATALOG+=("ikllama|$use|$(kcpp_file_name "$name")|$size|$desc")
        KOBOLDCPP_TEXT_SOURCES+=("$(kcpp_file_name "$name")|$name")
    done
}
KOBOLDCPP_TEXT_SOURCES=()
kcpp_add_text_catalog

# Searching for more models ("Search" in the model menu): Ollama's
# library (ollama.com, read like a browser does: it has no search API;
# sizes from its registry), Hugging Face's API (llama.cpp) and LocalAI's
# own gallery API.
OLLAMA_SITE="https://ollama.com"
OLLAMA_REGISTRY="https://registry.ollama.ai"
HF_SITE="https://huggingface.co"
HF_API="$HF_SITE/api"
# The recommended models, kept up to date in the repository (see
# models.list), and LocalAI's gallery index (the one its server reads).
MODEL_LIST_URL="https://raw.githubusercontent.com/miqcasrag/ai-manager/main/models.list"
LOCALAI_GALLERY_INDEX="https://raw.githubusercontent.com/mudler/LocalAI/master/gallery/index.yaml"
MODEL_CHECK_HOURS=24

# Share of the machine's total RAM kept for the system and other services
# (never less than 2 GB); the rest is what a model may use.
RAM_RESERVE_PCT=25

KEEP_ALIVE_DEFAULT="5m"
CONTEXT_DEFAULT=8192

# ============================================================
# Colours
# ============================================================

if [[ -t 1 ]]; then
    RESET="\033[0m"
    BOLD="\033[1m"
    DIM="\033[2m"
    GREEN="\033[32m"
    RED="\033[31m"
    YELLOW="\033[33m"
    CYAN="\033[36m"
else
    RESET=""
    BOLD=""
    DIM=""
    GREEN=""
    RED=""
    YELLOW=""
    CYAN=""
fi

# ============================================================
# UI
# ============================================================

clear_screen() {
    clear 2>/dev/null || true
}

header() {
    clear_screen

    echo
    echo -e "${BOLD}${1:-AI Manager}${RESET}"
    echo "────────────────────────────────────────"
    echo
}

success() {
    echo -e "${GREEN}✓${RESET} $1"
}

error() {
    echo -e "${RED}✗${RESET} $1"
}

warning() {
    echo -e "${YELLOW}!${RESET} $1"
}

info() {
    echo -e "${CYAN}›${RESET} $1"
}

pause() {
    echo
    read -r -p "Press Enter to continue..."
}

confirm() {
    local answer

    read -r -p "$1 [y/N]: " answer

    [[ "$answer" =~ ^[Yy]$ ]]
}

confirm_yes() {
    # Same as confirm, but Enter means yes.
    local answer

    read -r -p "$1 [Y/n]: " answer

    [[ -z "$answer" || "$answer" =~ ^[Yy]$ ]]
}

invalid_selection() {
    error "Invalid selection."
    sleep 1
}

# ============================================================
# Settings (ai/manager.conf, KEY=value)
# ============================================================

get_setting() {

    # $1 = key, $2 = default. Read with bash alone (no grep/tail/cut):
    # it's called hundreds of times while writing the configuration.
    local value="" line

    if [[ -f "$SETTINGS_FILE" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" == "$1="* ]] && value="${line#*=}"
        done < "$SETTINGS_FILE"
    fi

    echo "${value:-${2:-}}"
}

ensure_app_dir() {
    # The app folder holds keys (librechat.env, docker-compose.yml with
    # Meilisearch's key, manager.conf) and the chats: only this user may
    # read it. Containers that run as root don't need the permission.
    mkdir -p "$APP_DIR"
    chmod 700 "$APP_DIR" 2>/dev/null || true
}

save_setting() {

    # $1 = key, $2 = value
    ensure_app_dir
    touch "$SETTINGS_FILE"

    if grep -qE "^$1=" "$SETTINGS_FILE"; then
        local tmp
        tmp="$(mktemp)"
        awk -v k="$1" -v v="$2" 'BEGIN { FS = OFS = "=" }
            $1 == k { print k "=" v; next } { print }' "$SETTINGS_FILE" > "$tmp" &&
            cat "$tmp" > "$SETTINGS_FILE"
        rm -f "$tmp"
    else
        echo "$1=$2" >> "$SETTINGS_FILE"
    fi

    chmod 600 "$SETTINGS_FILE" 2>/dev/null || true
}

random_hex() {

    # $1 = number of bytes; prints 2*$1 hex characters.
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "$1"
    else
        head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'
        echo
    fi
}

is_installed() {
    [[ -f "$COMPOSE_FILE" ]]
}

# ------------------------------------------------------------
# Server (runs the models) and client (the web page you chat in)
# ------------------------------------------------------------

server_kind() {
    # ollama (default) | llamacpp | localai | koboldcpp | ikllama
    get_setting SERVER ollama
}

server_label() {
    case "${1:-$(server_kind)}" in
        llamacpp) echo "llama.cpp" ;;
        localai)  echo "LocalAI" ;;
        koboldcpp) echo "KoboldCpp" ;;
        ikllama)  echo "ik_llama.cpp" ;;
        *)        echo "Ollama" ;;
    esac
}

server_container() {
    case "$(server_kind)" in
        llamacpp) echo "$LLAMACPP_CONTAINER" ;;
        localai)  echo "$LOCALAI_CONTAINER" ;;
        koboldcpp) echo "$KOBOLDCPP_CONTAINER" ;;
        ikllama)  echo "$IKLLAMA_CONTAINER" ;;
        *)        echo "$OLLAMA_CONTAINER" ;;
    esac
}

server_service() {
    # Its name in docker-compose.yml.
    case "$(server_kind)" in
        llamacpp) echo "llamacpp" ;;
        localai)  echo "localai" ;;
        koboldcpp) echo "koboldcpp" ;;
        ikllama)  echo "ikllama" ;;
        *)        echo "ollama" ;;
    esac
}

server_internal_port() {
    # The port inside its container (and its default on this machine).
    case "$(server_kind)" in
        llamacpp) echo "$LLAMACPP_PORT" ;;
        localai)  echo "$LOCALAI_PORT" ;;
        koboldcpp) echo "$KOBOLDCPP_PORT" ;;
        ikllama)  echo "$IKLLAMA_PORT" ;;
        *)        echo "$OLLAMA_PORT" ;;
    esac
}

server_port() {
    # Its port on this machine: the default, or a free one picked at
    # install when another program had it.
    get_setting SERVER_PORT "$(server_internal_port)"
}

pick_server_port() {

    # At install: the default port, or the next free one after it.
    local port tries=0
    port="$(server_internal_port)"
    while port_in_use "$port" && (( tries < 50 )); do
        port=$((port + 1))
        tries=$((tries + 1))
    done
    if port_in_use "$port"; then
        error "No free port near $(server_internal_port) for $(server_label)."
        return 1
    fi
    if [[ "$port" != "$(server_internal_port)" ]]; then
        info "Port $(server_internal_port) is used by another program: $(server_label) will use $port."
        save_setting SERVER_PORT "$port"
    else
        save_setting SERVER_PORT ""
    fi
}

server_url() {
    echo "http://127.0.0.1:$(server_port)"
}

server_has_web() {
    # The server's own web page can be the client.
    [[ "${1:-$(server_kind)}" != "ollama" && "${1:-$(server_kind)}" != "ikllama" ]]
}

server_makes_images() {
    # LocalAI always; KoboldCpp once a picture model is installed.
    case "$(server_kind)" in
        localai)   return 0 ;;
        koboldcpp) [[ -n "$(kcpp_image_model)" ]] ;;
        *)         return 1 ;;
    esac
}

gpu_vendor() {

    # nvidia | amd | intel | "" -- the graphics card the server can use.
    # With several (e.g. integrated Intel + NVIDIA), the dedicated one wins.
    local f v found=""
    for f in /sys/class/drm/card*/device/vendor; do
        [[ -r "$f" ]] || continue
        read -r v < "$f" 2>/dev/null || continue
        case "$v" in
            0x10de) echo nvidia; return 0 ;;
            0x1002) found="amd" ;;
            0x8086) [[ -z "$found" ]] && found="intel" ;;
        esac
    done
    echo "$found"
}

gpu_label() {
    case "$(gpu_vendor)" in
        nvidia) echo "NVIDIA" ;;
        amd)    echo "AMD" ;;
        intel)  echo "Intel" ;;
        *)      echo "GPU" ;;
    esac
}

server_gpu_capable() {
    # Which servers can use which graphics here:
    #   NVIDIA  all (CUDA; needs the NVIDIA Container Toolkit)
    #   AMD     all (Ollama and LocalAI with ROCm, llama.cpp and KoboldCpp
    #           with Vulkan)
    #   Intel   llama.cpp and KoboldCpp (Vulkan), LocalAI (oneAPI); not
    #           Ollama's image
    #   ik_llama.cpp is built for the CPU only.
    [[ "$(server_kind)" == "ikllama" ]] && return 1
    case "$(gpu_vendor)" in
        nvidia|amd) return 0 ;;
        intel)      [[ "$(server_kind)" != "ollama" ]] ;;
        *)          return 1 ;;
    esac
}

gpu_enabled() {
    server_gpu_capable && [[ "$(get_setting GPU 0)" == "1" ]]
}

server_image() {
    # The server's image for this machine's graphics (or the CPU one).
    local vendor=""
    gpu_enabled && vendor="$(gpu_vendor)"

    case "$(server_kind):$vendor" in
        llamacpp:nvidia)        echo "$LLAMACPP_IMAGE_CUDA" ;;
        llamacpp:amd|llamacpp:intel) echo "$LLAMACPP_IMAGE_VULKAN" ;;
        llamacpp:*)             echo "$LLAMACPP_IMAGE_CPU" ;;
        localai:nvidia)         echo "$LOCALAI_IMAGE_NVIDIA" ;;
        localai:amd)            echo "$LOCALAI_IMAGE_AMD" ;;
        localai:intel)          echo "$LOCALAI_IMAGE_INTEL" ;;
        localai:*)              echo "$LOCALAI_IMAGE_CPU" ;;
        koboldcpp:*)            echo "$KOBOLDCPP_IMAGE" ;;
        ikllama:*)              echo "$IKLLAMA_IMAGE" ;;
        ollama:amd)             echo "$OLLAMA_IMAGE_AMD" ;;
        *)                      echo "$OLLAMA_IMAGE" ;;
    esac
}

nvidia_toolkit_ready() {
    # Docker can hand NVIDIA cards to containers.
    docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q nvidia
}

install_nvidia_toolkit() {

    # NVIDIA Container Toolkit from NVIDIA's own repository, then Docker
    # configured to use it. The NVIDIA driver itself must be installed.
    if ! command -v nvidia-smi >/dev/null 2>&1; then
        error "The NVIDIA driver isn't installed (no nvidia-smi): install it first,"
        error "from your distribution, then turn the GPU on again."
        return 1
    fi

    info "Docker needs the NVIDIA Container Toolkit to use the card."
    confirm_yes "Install it from NVIDIA's repository?" || return 1
    ensure_sudo_cached "Installing the NVIDIA Container Toolkit" || return 1

    local base="https://nvidia.github.io/libnvidia-container"

    case "$(distro_family)" in
        debian)
            curl -fsSL "$base/gpgkey" |
                sudo gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg || return 1
            curl -fsSL "$base/stable/deb/nvidia-container-toolkit.list" |
                sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' |
                sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null || return 1
            PKG_INDEX_UPDATED=0
            pkg_install nvidia-container-toolkit || return 1
            ;;
        fedora)
            curl -fsSL "$base/stable/rpm/nvidia-container-toolkit.repo" |
                sudo tee /etc/yum.repos.d/nvidia-container-toolkit.repo >/dev/null || return 1
            pkg_install nvidia-container-toolkit || return 1
            ;;
        arch)
            pkg_install nvidia-container-toolkit || return 1
            ;;
        *)
            error "Unsupported distribution: install the NVIDIA Container Toolkit manually."
            return 1
            ;;
    esac

    sudo nvidia-ctk runtime configure --runtime=docker >/dev/null &&
        sudo systemctl restart docker || { error "Couldn't configure Docker for NVIDIA."; return 1; }

    success "NVIDIA Container Toolkit installed."
}

ensure_gpu_ready() {
    # Before turning the GPU on: what the host needs for this vendor.
    [[ "$(gpu_vendor)" == "nvidia" ]] || return 0
    nvidia_toolkit_ready && return 0
    install_nvidia_toolkit
}

server_api_key() {
    # Key the clients and this script use to reach llama.cpp / LocalAI
    # (Ollama has none: it only listens on 127.0.0.1).
    local key
    key="$(get_setting SERVER_API_KEY)"
    if [[ -z "$key" ]]; then
        key="sk-$(random_hex 24)"
        save_setting SERVER_API_KEY "$key"
    fi
    echo "$key"
}

client_kind() {
    # librechat (default) | openwebui | builtin
    get_setting CLIENT librechat
}

ui_kind() {
    # Kept for the client-specific code below.
    client_kind
}

ui_label() {
    case "$(client_kind)" in
        openwebui) echo "Open WebUI" ;;
        builtin)   echo "$(server_label) web" ;;
        *)         echo "LibreChat" ;;
    esac
}

ui_port() {
    case "$(client_kind)" in
        openwebui) get_setting UI_PORT "$OWUI_PORT_DEFAULT" ;;
        builtin)   server_port ;;
        *)         get_setting UI_PORT "$LC_PORT_DEFAULT" ;;
    esac
}

ui_container() {
    case "$(client_kind)" in
        openwebui) echo "ai-open-webui" ;;
        builtin)   server_container ;;
        *)         echo "ai-librechat" ;;
    esac
}

# ============================================================
# System: distribution, packages, sudo
# ============================================================

os_release_value() {
    # $1 = field of /etc/os-release (ID, ID_LIKE, VERSION_CODENAME...)
    (
        # shellcheck disable=SC1090
        . "$OS_RELEASE_FILE" 2>/dev/null
        printf '%s\n' "${!1:-}"
    )
}

distro_family() {

    # debian | fedora | arch | unknown -- derivatives follow their parent.
    local id like
    id="$(os_release_value ID)"
    like="$(os_release_value ID_LIKE)"

    case " $id $like " in
        *" debian "*|*" ubuntu "*|*" raspbian "*) echo "debian" ;;
        *" fedora "*)                              echo "fedora" ;;
        *" arch "*)                                echo "arch" ;;
        *)                                         echo "unknown" ;;
    esac
}

ensure_sudo_cached() {

    # $1 = what needs it. Returns 1 when sudo can't be had, so the
    # caller stops before changing anything.
    local reason="$1"

    [[ "$EUID" -eq 0 ]] && return 0

    if ! command -v sudo >/dev/null 2>&1; then
        error "$reason needs administrator rights, but sudo is not installed."
        case "$(distro_family)" in
            fedora|arch)
                info "As root: install sudo, then add your user to the wheel group:"
                echo "    usermod -aG wheel ${USER:-$(whoami)}"
                ;;
            *)
                info "As root: install sudo (apt install sudo), then add your user to the sudo group:"
                echo "    usermod -aG sudo ${USER:-$(whoami)}"
                ;;
        esac
        info "Log out and back in, then try again."
        return 1
    fi

    sudo -n true 2>/dev/null && return 0

    info "$reason needs administrator rights (sudo)."

    if ! sudo -v; then
        error "No administrator rights (sudo) -- cancelled, nothing was changed."
        return 1
    fi

    return 0
}

PKG_INDEX_UPDATED=0

pkg_install() {

    case "$(distro_family)" in

        debian)
            if [[ "$PKG_INDEX_UPDATED" -eq 0 ]]; then
                sudo apt-get update -qq || return 1
                PKG_INDEX_UPDATED=1
            fi
            sudo apt-get install -y "$@"
            ;;

        fedora)
            sudo dnf install -y "$@"
            ;;

        arch)
            # No -Sy: a sync without a full upgrade is a partial upgrade.
            if ! sudo pacman -S --needed --noconfirm "$@"; then
                warning "If pacman couldn't find a package, update the system first: sudo pacman -Syu"
                return 1
            fi
            ;;

        *)
            error "Unsupported distribution: install manually: $*"
            return 1
            ;;

    esac
}

selinux_active() {
    command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled
}

volume_label() {
    # Bind mounts need a SELinux label on Fedora; nothing elsewhere.
    selinux_active && echo ":z"
}

port_in_use() {
    # Listening on this machine (ss), or, without ss, accepting
    # connections on 127.0.0.1.
    if command -v ss >/dev/null 2>&1; then
        ss -Hltn "sport = :$1" 2>/dev/null | grep -q .
    else
        timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$1" 2>/dev/null
    fi
}

mem_available_mb() {
    awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null
}

mem_total_mb() {
    awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null
}

# ============================================================
# Docker
# ============================================================

check_docker() {

    if ! command -v docker >/dev/null 2>&1; then
        error "Docker is not installed. Run Setup > Install."
        return 1
    fi

    if ! docker info >/dev/null 2>&1; then

        if docker info 2>&1 | grep -qi "permission denied"; then
            error "Docker is installed, but this user cannot access it."
            info "Log out and back in (or run: newgrp docker), then try again."
        else
            error "Docker daemon is not running or is not reachable."
            info "Try: sudo systemctl start docker"
        fi

        return 1
    fi

    if ! docker compose version >/dev/null 2>&1; then
        error "Docker Compose is not installed."
        return 1
    fi

    return 0
}

compose() {
    (
        cd "$APP_DIR" || exit 1
        docker compose "$@"
    )
}

container_state() {
    # running | exited | created | restarting | missing
    docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null || echo "missing"
}

remove_docker_conflicts() {

    local family pkg
    local -a candidates=() installed=()
    family="$(distro_family)"

    case "$family" in
        debian) candidates=(docker.io docker-compose docker-compose-v2 docker-doc podman-docker containerd runc) ;;
        fedora) candidates=(docker docker-client docker-client-latest docker-common docker-latest
                            docker-latest-logrotate docker-logrotate docker-selinux docker-engine-selinux
                            docker-engine) ;;
        *)      return 0 ;;
    esac

    for pkg in "${candidates[@]}"; do
        if [[ "$family" == "debian" ]]; then
            dpkg -s "$pkg" >/dev/null 2>&1 && installed+=("$pkg")
        else
            rpm -q "$pkg" >/dev/null 2>&1 && installed+=("$pkg")
        fi
    done

    [[ ${#installed[@]} -eq 0 ]] && return 0

    warning "Removing packages that conflict with Docker's own: ${installed[*]}"

    if [[ "$family" == "debian" ]]; then
        sudo apt-get remove -y "${installed[@]}"
    else
        sudo dnf remove -y "${installed[@]}"
    fi
}

install_docker_dnf_repo() {

    local url="https://download.docker.com/linux/fedora/docker-ce.repo"

    if [[ ! -f /etc/yum.repos.d/docker-ce.repo ]]; then

        pkg_install dnf-plugins-core || true

        # Fedora 41+ (dnf5) and older releases (dnf4) use different syntax.
        if ! sudo dnf config-manager addrepo --from-repofile "$url" 2>/dev/null &&
           ! sudo dnf config-manager --add-repo "$url"; then
            error "Could not add Docker's repository."
            return 1
        fi

    fi

    pkg_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

install_docker_apt_repo() {

    pkg_install ca-certificates curl || return 1

    sudo install -m 0755 -d /etc/apt/keyrings

    local os_id os_like repo codename

    os_id="$(os_release_value ID)"
    os_like="$(os_release_value ID_LIKE)"

    if [[ "$os_id" == "ubuntu" || "$os_like" == *ubuntu* ]]; then
        repo="ubuntu"
        codename="$(os_release_value UBUNTU_CODENAME)"
        [[ -z "$codename" ]] && codename="$(os_release_value VERSION_CODENAME)"
    else
        repo="debian"
        codename="$(os_release_value DEBIAN_CODENAME)"
        [[ -z "$codename" ]] && codename="$(os_release_value VERSION_CODENAME)"
    fi

    if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
        sudo curl -fsSL "https://download.docker.com/linux/$repo/gpg" -o /etc/apt/keyrings/docker.asc || return 1
        sudo chmod a+r /etc/apt/keyrings/docker.asc
    fi

    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$repo $codename stable" |
        sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

    PKG_INDEX_UPDATED=0
    pkg_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

install_docker_engine() {

    # Docker's own package repository (Debian/Fedora); Arch packages it itself.
    remove_docker_conflicts

    case "$(distro_family)" in
        debian) install_docker_apt_repo || return 1 ;;
        fedora) install_docker_dnf_repo || return 1 ;;
        arch)   pkg_install docker docker-compose || return 1 ;;
        *)
            error "Unsupported distribution. Supported: Debian, Ubuntu, Fedora, Arch and"
            error "their derivatives. Install Docker manually, then run Install again."
            return 1
            ;;
    esac

    sudo systemctl enable --now docker
}

install_dependencies() {

    # curl, git (script self-update), jq and ss (iproute2) + Docker. Returns 2 when the user was
    # just added to the docker group (needs a new login before Docker works).
    local -a pkgs=()

    command -v curl >/dev/null 2>&1 || pkgs+=(curl)
    command -v git  >/dev/null 2>&1 || pkgs+=(git)
    command -v jq   >/dev/null 2>&1 || pkgs+=(jq)
    command -v ss   >/dev/null 2>&1 || pkgs+=(iproute2)

    if [[ ${#pkgs[@]} -gt 0 ]]; then
        ensure_sudo_cached "Installing ${pkgs[*]}" || return 1
        pkg_install "${pkgs[@]}" || { error "Could not install ${pkgs[*]}."; return 1; }
    fi

    if ! command -v docker >/dev/null 2>&1; then
        info "Docker is not installed: installing it from Docker's official repository."
        ensure_sudo_cached "Installing Docker" || return 1
        install_docker_engine || { error "Docker installation failed."; return 1; }
        success "Docker installed."
    elif ! docker compose version >/dev/null 2>&1; then
        ensure_sudo_cached "Installing Docker Compose" || return 1
        case "$(distro_family)" in
            arch) pkg_install docker-compose ;;
            *)    pkg_install docker-compose-plugin ;;
        esac || { error "Could not install Docker Compose."; return 1; }
    fi

    if ! docker info >/dev/null 2>&1 && docker info 2>&1 | grep -qi "permission denied"; then
        ensure_sudo_cached "Adding your user to the docker group" || return 1
        sudo usermod -aG docker "${USER:-$(whoami)}" || return 1
        success "Added ${USER:-$(whoami)} to the docker group."
        return 2
    fi

    if ! docker info >/dev/null 2>&1; then
        ensure_sudo_cached "Starting Docker" || return 1
        sudo systemctl enable --now docker >/dev/null 2>&1
    fi

    check_docker
}

# ============================================================
# Ollama (own container, independent of any other Ollama)
# ============================================================

ollama_running() {
    curl -fsS "$(server_url)/api/version" >/dev/null 2>&1
}

ollama_version() {
    curl -fsS "$(server_url)/api/version" 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1
}

ol() {
    # The ollama CLI inside the container (it talks to this Ollama only).
    local -a tty=()
    [[ -t 0 && -t 1 ]] && tty=(-t)
    docker exec -i "${tty[@]}" "$OLLAMA_CONTAINER" ollama "$@"
}

# ============================================================
# Server layer: the same operations for every server
# ============================================================

server_api() {

    # $1 = method, $2 = path, $3 = JSON body (optional). Calls the server's
    # HTTP API on 127.0.0.1 with its key (all but Ollama). Timeout in
    # seconds: API_TIMEOUT (default 30).
    local method="$1" path="$2" body="${3:-}"
    local -a args=(-fsS -m "${API_TIMEOUT:-30}" -X "$method")

    [[ -n "$body" ]] && args+=(-H "Content-Type: application/json" -d "$body")

    # The key goes through a pipe, not the command line (which every
    # user on the machine can see in the process list).
    if [[ "$(server_kind)" == "ollama" ]]; then
        curl "${args[@]}" "$(server_url)$path" 2>/dev/null
    else
        curl "${args[@]}" -H @- "$(server_url)$path" 2>/dev/null \
            <<< "Authorization: Bearer $(server_api_key)"
    fi
}

urlencode() {
    jq -rn --arg v "$1" '$v | @uri'
}

server_running() {
    case "$(server_kind)" in
        llamacpp) curl -fsS -m 5 "$(server_url)/health" >/dev/null 2>&1 ;;
        localai)  curl -fsS -m 5 "$(server_url)/readyz" >/dev/null 2>&1 ;;
        koboldcpp) curl -fsS -m 5 "$(server_url)/api/extra/version" >/dev/null 2>&1 ;;
        ikllama)  curl -fsS -m 5 "$(server_url)/health" >/dev/null 2>&1 ;;
        *)        ollama_running ;;
    esac
}

server_version() {
    case "$(server_kind)" in
        llamacpp) server_api GET /props | jq -r '.build_info // empty' 2>/dev/null | head -n1 ;;
        localai)  server_api GET /version | jq -r '.version // empty' 2>/dev/null | head -n1 ;;
        koboldcpp) server_api GET /api/extra/version | jq -r '.version // empty' 2>/dev/null | head -n1 ;;
        ikllama)  echo "built $(docker image inspect -f '{{.Created}}' "$IKLLAMA_IMAGE" 2>/dev/null | cut -c1-10)" ;;
        *)        ollama_version ;;
    esac
}

wait_for_server() {

    # LocalAI's first start installs its backends: give it longer.
    local i tries=60
    [[ "$(server_kind)" == "localai" || "$(server_kind)" == "koboldcpp" || "$(server_kind)" == "ikllama" ]] && tries=300
    for i in $(seq 1 "$tries"); do
        server_running && return 0
        sleep 1
    done
    return 1
}

ensure_server_running() {

    if [[ "$(server_kind)" == "ikllama" ]] && ik_cpu_changed; then
        warning "ik_llama.cpp was built for another CPU: rebuild it in Setup > Update."
    fi

    server_running && return 0

    check_docker || return 1
    compose up -d "$(server_service)" >/dev/null 2>&1 ||
        { error "Could not start $(server_label)."; return 1; }
    wait_for_server ||
        { error "$(server_label) is not answering on $(server_url) (see Server > Logs)."; return 1; }
}

apply_server_settings() {

    # Regenerates the compose file and recreates only the server container.
    write_interface_files "$(default_model)"
    compose up -d "$(server_service)" >/dev/null 2>&1 ||
        { error "Could not restart $(server_label)."; return 1; }
    wait_for_server ||
        { error "$(server_label) is not answering on $(server_url)."; return 1; }
    # KoboldCpp reads its options when it loads a model.
    [[ "$(server_kind)" == "koboldcpp" ]] && kcpp_unload
    return 0
}

update_server_image() {

    if [[ "$(server_kind)" == "ikllama" ]]; then
        ik_build_image || return 1
        compose up -d "$(server_service)" >/dev/null 2>&1 ||
            { error "$(server_label) update failed."; return 1; }
        wait_for_server || { error "$(server_label) is not answering on $(server_url)."; return 1; }
        success "$(server_label) $(server_version)."
        return 0
    fi

    info "Updating the $(server_label) image..."
    compose pull "$(server_service)" && compose up -d "$(server_service)" >/dev/null 2>&1 ||
        { error "$(server_label) update failed."; return 1; }
    wait_for_server || { error "$(server_label) is not answering on $(server_url)."; return 1; }
    success "$(server_label) $(server_version)."
}

installed_models() {
    case "$(server_kind)" in
        llamacpp)
            server_api GET /models |
                jq -r '.data[]? | select((.status.value // "") != "incomplete" and (.status.value // "") != "downloading") | .id' 2>/dev/null
            ;;
        localai)
            server_api GET /v1/models | jq -r '.data[]?.id' 2>/dev/null
            ;;
        koboldcpp)
            # Its files (the server needn't be running); pictures last.
            kcpp_text_models
            kcpp_image_files
            ;;
        ikllama)
            kcpp_text_models
            ;;
        *)
            ol list 2>/dev/null | awk 'NR > 1 { print $1 }'
            ;;
    esac
}

model_installed() {
    installed_models | grep -qixF "$1"
}

server_loaded_models() {
    # Models in RAM right now (empty when the server can't tell).
    case "$(server_kind)" in
        llamacpp)
            server_api GET /models |
                jq -r '.data[]? | select(.status.value == "loaded") | .id' 2>/dev/null
            ;;
        localai) ;;
        ikllama)
            server_api GET /running |
                jq -r '.running[]? | select((.state // "ready") == "ready") | .model' 2>/dev/null
            ;;
        koboldcpp)
            # The first entry is the loaded one ("inactive" when none).
            server_api GET /v1/models |
                jq -r '.data[0].id // empty | select(. != "inactive") | sub("^koboldcpp/"; "")' 2>/dev/null
            ;;
        *)
            ol ps 2>/dev/null | awk 'NR > 1 { print $1 }'
            ;;
    esac
}

server_pull_model() {
    case "$(server_kind)" in
        llamacpp) llamacpp_pull_model "$1" ;;
        localai)  localai_pull_model "$1" ;;
        koboldcpp) kcpp_pull_model "$1" ;;
        ikllama)  kcpp_pull_model "$1" && ik_write_config ;;
        *)        ollama_pull_model "$1" ;;
    esac
}

server_rm_model() {
    case "$(server_kind)" in
        llamacpp) server_api DELETE "/models?model=$(urlencode "$1")" >/dev/null ;;
        localai)  server_api POST "/models/delete/$(urlencode "$1")" >/dev/null ;;
        koboldcpp) kcpp_rm_model "$1" ;;
        ikllama)  kcpp_rm_model "$1" && ik_write_config ;;
        *)        ol rm "$1" ;;
    esac
}

server_search_model() {
    case "$(server_kind)" in
        llamacpp) search_hf_model ;;
        localai)  search_localai_gallery ;;
        koboldcpp|ikllama) search_kcpp_model ;;
        *)        search_library_model ;;
    esac
}

server_search_label() {
    case "$(server_kind)" in
        llamacpp) echo "Search Hugging Face" ;;
        localai)  echo "Search LocalAI's gallery" ;;
        koboldcpp|ikllama) echo "Search Hugging Face" ;;
        *)        echo "Search ollama.com" ;;
    esac
}

progress_line() {
    # $1 = done bytes, $2 = total bytes: "  42%  1.2 / 2.9 GB" on one line.
    awk -v d="$1" -v t="$2" 'BEGIN {
        if (t > 0) printf "\r  %3d%%  %.1f / %.1f GB   ", d * 100 / t, d / 1e9, t / 1e9
        else       printf "\r  %.1f GB   ", d / 1e9 }' >&2
}

llamacpp_pull_model() {

    # $1 = Hugging Face "repo:quant". llama.cpp's router downloads it into
    # its cache (POST /models); its progress shows in GET /models.
    local model="$1" body status got total

    body="$(jq -cn --arg m "$model" '{model: $m}')"
    if ! server_api POST /models "$body" >/dev/null; then
        error "llama.cpp refused $model: Server > Logs shows why (a wrong repo:quant name,"
        error "or no file in the repo named with that quantization)."
        return 1
    fi

    # Its entry may be listed with another case; a model already on disk
    # can skip "downloading". Ends when it's listed as ready, fails if
    # the download stops, and says so if nothing moves for 10 minutes
    # (the download may still go on in the server).
    local value last=-1 still=0
    info "Downloading (it may stay at 0% for a while while it starts)..."
    while true; do
        sleep 2
        status="$(server_api GET /models | jq -c --arg m "${model,,}" --arg r "${model%%:*}" '
            [.data[]?] as $all
            | ([$all[] | select((.id | ascii_downcase) == $m
                                or ((.aliases // []) | map(ascii_downcase) | index($m)))]
               + [$all[] | select(.id | ascii_downcase | startswith($r | ascii_downcase))])
            | map(.status) | first // empty' 2>/dev/null)"
        value="$(jq -r '.value // empty' <<< "$status" 2>/dev/null)"

        case "$value" in
            downloading)
                got="$(jq '[.progress // {} | .[]? | .done // 0] | add // 0' <<< "$status")"
                total="$(jq '[.progress // {} | .[]? | .total // 0] | add // 0' <<< "$status")"
                progress_line "$got" "$total"
                if [[ "$got" == "$last" ]]; then
                    still=$((still + 2))
                else
                    still=0
                    last="$got"
                fi
                ;;
            incomplete)
                echo >&2
                error "The download of $model stopped before the end: download it again to resume."
                return 1
                ;;
            unloaded|loaded|sleeping|loading)
                echo >&2
                return 0
                ;;
            *)
                # Not listed yet (or under a name of its own): ready once
                # it shows among the installed models.
                still=$((still + 2))
                if model_installed "$model"; then
                    echo >&2
                    return 0
                fi
                ;;
        esac

        if (( still >= 600 )); then
            echo >&2
            warning "No progress for 10 minutes. The download may still be going on in"
            warning "llama.cpp: check Server > Logs, and Models > Remove to see if it's there."
            return 1
        fi
    done
}

localai_pull_model() {

    # $1 = LocalAI gallery name. POST /models/apply starts a job; its
    # progress and result come from /models/jobs/<uuid>.
    local model="$1" body job state progress err

    body="$(jq -cn --arg id "localai@$model" '{id: $id}')"
    job="$(server_api POST /models/apply "$body" | jq -r '.uuid // empty' 2>/dev/null)"

    if [[ -z "$job" ]]; then
        error "LocalAI refused $model (check the name in its gallery)."
        return 1
    fi

    while true; do
        sleep 2
        state="$(server_api GET "/models/jobs/$job")"
        progress="$(jq -r '.progress // 0 | floor' <<< "$state" 2>/dev/null)"
        printf "\r  %3s%%   " "${progress:-0}" >&2

        if [[ "$(jq -r '.processed // false' <<< "$state" 2>/dev/null)" == "true" ]]; then
            echo >&2
            err="$(jq -r '.error // empty | if type == "object" then (.message // tostring) else tostring end' <<< "$state" 2>/dev/null)"
            if [[ -n "$err" && "$err" != "null" ]]; then
                if [[ "$err" == *"no model found"* ]]; then
                    error "LocalAI's gallery has no model named $model."
                    error "Run Setup > Update (it refreshes LocalAI and its gallery) and try again."
                else
                    error "LocalAI: $err"
                fi
                return 1
            fi
            return 0
        fi
    done
}

# ------------------------------------------------------------
# KoboldCpp: its GGUF files live in ./data/koboldcpp (text models in
# models/, picture models in pictures/), downloaded by this script from
# Hugging Face. Router mode loads the text model a request names, one at
# a time; the picture model in use (if any) loads alongside it.
# ------------------------------------------------------------

kcpp_dir() {
    # GGUF files kept by this script: KoboldCpp's or ik_llama.cpp's.
    if [[ "$(server_kind)" == "ikllama" ]]; then
        echo "$DATA_DIR/ikllama"
    else
        echo "$DATA_DIR/koboldcpp"
    fi
}

kcpp_safe_name() {
    # File names this script keeps and writes into configuration files:
    # letters, digits and . _ - only.
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.gguf$ ]]
}

kcpp_text_models() {
    # (Files with other names, put there by hand, are left out.)
    local f
    while IFS= read -r f; do
        kcpp_safe_name "$f" && echo "$f"
    done < <(find "$(kcpp_dir)/models" -maxdepth 1 -type f -name '*.gguf' -printf '%f\n' 2>/dev/null | sort)
}

kcpp_image_files() {
    find "$(kcpp_dir)/pictures" -maxdepth 1 -type f -name '*.gguf' -printf '%f\n' 2>/dev/null | sort
}

kcpp_image_model() {
    # The picture model in use (empty when none is installed).
    local m
    m="$(get_setting KCPP_IMAGE_MODEL)"
    [[ -n "$m" && -f "$(kcpp_dir)/pictures/$m" ]] && echo "$m"
    return 0
}

kcpp_source() {
    # $1 = file name -> where it comes from ("repo:quant" or "repo/file").
    local entry
    for entry in "${KOBOLDCPP_TEXT_SOURCES[@]}" "${KOBOLDCPP_IMAGE_SOURCES[@]}"; do
        [[ "${entry%%|*}" == "$1" ]] && { echo "${entry#*|}"; return 0; }
    done
    entry="$(awk -F'|' -v n="$1" '$1 == n { print; exit }' "$(kcpp_dir)/sources" 2>/dev/null)"
    [[ -n "$entry" ]] && { echo "${entry#*|}"; return 0; }
    return 1
}

kcpp_register_source() {
    # $1 = file name, $2 = source (models found with Search).
    kcpp_source "$1" >/dev/null && return 0
    mkdir -p "$(kcpp_dir)"
    echo "$1|$2" >> "$(kcpp_dir)/sources"
}

kcpp_write_config() {

    # Base options for every model it loads (a .kcpps file is JSON with
    # KoboldCpp's option names): context, graphics, picture model.
    local dir gpu image
    dir="$(kcpp_dir)"
    mkdir -p "$dir/config" "$dir/models" "$dir/pictures"

    gpu='{gpulayers: 0}'
    if gpu_enabled; then
        case "$(gpu_vendor)" in
            nvidia) gpu='{gpulayers: -1, usecuda: []}' ;;
            *)      gpu='{gpulayers: -1, usevulkan: []}' ;;
        esac
    fi

    image="$(kcpp_image_model)"
    [[ -n "$image" ]] && image="/pictures/$image"

    jq -n --argjson ctx "$(context_length)" --arg sd "$image" \
        "{contextsize: \$ctx, quiet: true, sdmodel: \$sd} + $gpu" > "$dir/config/base.kcpps"
}

kcpp_unload() {
    # Frees the RAM: the next request loads its model with the new options.
    server_running || return 0
    if [[ "$(server_kind)" == "ikllama" ]]; then
        server_api GET /unload >/dev/null
    else
        server_api POST /api/admin/reload_config '{"filename":"unload_model"}' >/dev/null
    fi
}

kcpp_hf_file() {

    # $1 = "repo:quant" -> "file sha256" of that quantization in the repo.
    local repo="${1%%:*}" quant="${1##*:}" info files
    info="$(curl -fsSL -m 20 "$HF_API/models/$repo?blobs=true" 2>/dev/null)"
    files="$(jq -r '.siblings[]?.rfilename | select(test("\\.gguf$"; "i")) | select(test("mmproj"; "i") | not)' <<< "$info" 2>/dev/null)"

    [[ -n "$files" ]] || { error "Can't read $repo on huggingface.co." >&2; return 1; }

    files="$(grep -iE "(^|[-_./])${quant}([-_.]|$)" <<< "$files" | sort | head -n1)"
    [[ -n "$files" ]] || { error "No $quant file in $repo." >&2; return 1; }

    if [[ "$files" =~ -0000[0-9]-of-0000[0-9] ]]; then
        error "$repo:$quant is split in several files: KoboldCpp needs a single file." >&2
        error "Pick a smaller quantization or another model." >&2
        return 1
    fi
    echo "$files $(jq -r --arg f "$files" '.siblings[] | select(.rfilename == $f) | .lfs.sha256 // empty' <<< "$info" 2>/dev/null)"
}

kcpp_hf_sha256() {
    # $1 = "repo/file" -> its SHA-256 on Hugging Face (empty if unknown).
    local repo file
    repo="$(cut -d/ -f1-2 <<< "$1")"
    file="$(cut -d/ -f3- <<< "$1")"
    curl -fsSL -m 20 "$HF_API/models/$repo?blobs=true" 2>/dev/null |
        jq -r --arg f "$file" '.siblings[]? | select(.rfilename == $f) | .lfs.sha256 // empty' 2>/dev/null
}

kcpp_download() {

    # $1 = URL, $2 = destination, $3 = expected SHA-256 (optional).
    # Resumes a cut download (.part); a file that doesn't match its
    # checksum is deleted.
    mkdir -p "$(dirname "$2")"
    curl -fL --retry 3 --progress-bar -C - -o "$2.part" "$1" || return 1

    if [[ -n "${3:-}" ]]; then
        info "Checking the file..."
        if [[ "$(sha256sum "$2.part" | cut -d' ' -f1)" != "$3" ]]; then
            rm -f "$2.part"
            error "The downloaded file is damaged (checksum mismatch): try again."
            return 1
        fi
    fi
    mv -f "$2.part" "$2"
}

kcpp_pull_model() {

    local name="$1" src file typed=0

    if ! src="$(kcpp_source "$name")"; then
        # A "repo:quant" typed by hand (CLI): saved under its file name.
        if [[ "$name" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+:[A-Za-z0-9._-]+$ ]]; then
            src="$name"
            name="$(kcpp_file_name "$src")"
            typed=1
        else
            error "Unknown model $name: use Search, or give it as repo:quant."
            return 1
        fi
    fi

    if ! kcpp_safe_name "$name"; then
        error "Unusable file name: $name"
        return 1
    fi

    if [[ "$src" == *:* ]]; then
        file="$(kcpp_hf_file "$src")" || return 1
        kcpp_download "$HF_SITE/${src%%:*}/resolve/main/${file%% *}" \
            "$(kcpp_dir)/models/$name" "${file#* }" || { error "The download of $name failed."; return 1; }
        [[ "$typed" == "1" ]] && kcpp_register_source "$name" "$src"
        return 0
    fi

    # A picture model: becomes the one in use.
    kcpp_download "$HF_SITE/$(cut -d/ -f1-2 <<< "$src")/resolve/main/$(cut -d/ -f3- <<< "$src")" \
        "$(kcpp_dir)/pictures/$name" "$(kcpp_hf_sha256 "$src")" || { error "The download of $name failed."; return 1; }
    save_setting KCPP_IMAGE_MODEL "$name"
    kcpp_write_config
    kcpp_unload
    info "Pictures with $name: it loads together with the chat model (more RAM)."
}

kcpp_rm_model() {

    local dir
    dir="$(kcpp_dir)"

    if [[ -f "$dir/pictures/$1" ]]; then
        rm -f "$dir/pictures/$1" || return 1
        if [[ "$(get_setting KCPP_IMAGE_MODEL)" == "$1" ]]; then
            save_setting KCPP_IMAGE_MODEL "$(kcpp_image_files | head -n1)"
            kcpp_write_config
            kcpp_unload
        fi
        return 0
    fi

    [[ -f "$dir/models/$1" ]] || return 1
    server_loaded_models | grep -qiF "${1%.gguf}" && kcpp_unload
    rm -f "$dir/models/$1"
}

search_kcpp_model() {
    # Hugging Face, as for llama.cpp; prints the file name it's saved as.
    local src name
    src="$(search_hf_model)" || return 1
    name="$(kcpp_file_name "$src")"
    kcpp_safe_name "$name" || { error "Unusable name: $src" >&2; return 1; }
    kcpp_register_source "$name" "$src"
    echo "$name"
}

model_makes_images() {
    # A model that creates pictures (LocalAI's from the catalogue,
    # KoboldCpp's by where it is kept).
    [[ "$(server_kind)" == "ikllama" ]] && return 1
    if [[ "$(server_kind)" == "koboldcpp" ]]; then
        kcpp_image_files | grep -qxF "$1"
        return
    fi
    printf '%s\n' "${MODEL_CATALOG[@]}" | grep -qE "^localai\|[a-z]+\|$(printf '%s' "$1" | sed 's/[.]/\\./g')\|[^|]*\|creates pictures"
}

server_test_model() {

    # $1 = model. Asks a short question and shows the speed (tokens/s);
    # a LocalAI picture model makes a small image instead.
    local model="$1" body reply start end secs tokens

    if [[ "$(server_kind)" == "ollama" ]]; then
        ol run "$model" --verbose "Responde en una frase: ¿qué es Tailscale?" 2>&1 |
            grep -vE '^(load duration|prompt eval count|prompt eval duration|eval count|eval duration)'
        echo
        info "\"eval rate\" is the speed: ~5 tokens/s or more is comfortable to read."
        return 0
    fi

    start="$(date +%s)"

    if model_makes_images "$model"; then
        if [[ "$(server_kind)" == "koboldcpp" ]]; then
            # The picture model loads with a chat model: wake one first.
            if [[ -z "$(server_loaded_models)" ]]; then
                info "Loading $(default_model) (pictures come with the chat model)..."
                body="$(jq -cn --arg m "$(default_model)" '{model: $m, max_tokens: 1, messages: [{role: "user", content: "hi"}]}')"
                API_TIMEOUT=900 server_api POST /v1/chat/completions "$body" >/dev/null
            fi
            body='{"prompt": "a red bicycle in a sunny street", "size": "256x256"}'
        else
            body="$(jq -cn --arg m "$model" '{model: $m, prompt: "a red bicycle in a sunny street", size: "256x256"}')"
        fi
        if ! API_TIMEOUT=1800 server_api POST /v1/images/generations "$body" >/dev/null; then
            error "$model couldn't make the picture (see Server > Logs)."
            return 1
        fi
        end="$(date +%s)"
        success "Picture made in $(( end - start )) s (256x256; bigger ones take longer)."
        return 0
    fi

    body="$(jq -cn --arg m "$model" '{model: $m, max_tokens: 200,
        messages: [{role: "user", content: "Responde en una frase: ¿qué es Tailscale?"}]}')"
    reply="$(API_TIMEOUT=900 server_api POST /v1/chat/completions "$body")"
    end="$(date +%s)"

    if [[ -z "$reply" ]]; then
        error "$model didn't answer (see Server > Logs)."
        return 1
    fi

    jq -r '.choices[0].message.content // empty' <<< "$reply" | sed 's/^/  /'
    echo

    secs=$(( end - start ))
    (( secs < 1 )) && secs=1
    tokens="$(jq -r '.timings.predicted_per_second // empty' <<< "$reply" 2>/dev/null)"
    if [[ -n "$tokens" ]]; then
        info "Speed: $(printf '%.1f' "$tokens") tokens/s (answer in $secs s, the first time includes loading)."
    else
        tokens="$(jq -r '.usage.completion_tokens // 0' <<< "$reply")"
        info "About $(( tokens / secs )) tokens/s (answer in $secs s, the first time includes loading)."
    fi
    info "~5 tokens/s or more is comfortable to read."
}

server_models_table() {
    # Installed models, one per line ("  name  size" where known).
    case "$(server_kind)" in
        ollama) ol list 2>/dev/null | awk 'NR > 1 { printf "  %-34s %s %s\n", $1, $3, $4 }' ;;
        *)      installed_models | sed 's/^/  /' ;;
    esac
}

keep_alive_seconds() {
    # "5m" / "1h" / "90s" -> seconds.
    local v
    v="$(current_keep_alive)"
    case "$v" in
        *h) echo $(( ${v%h} * 3600 )) ;;
        *m) echo $(( ${v%m} * 60 )) ;;
        *s) echo "${v%s}" ;;
        *)  echo 300 ;;
    esac
}

render_gids() {
    # Groups that own the GPU devices (for containers that don't run as root).
    stat -c '%g' /dev/dri/renderD* /dev/dri/card* /dev/kfd 2>/dev/null | sort -u
}

# ------------------------------------------------------------
# Search: Hugging Face (llama.cpp) and LocalAI's gallery
# ------------------------------------------------------------

search_hf_model() {

    # Interactive (menus on stderr): GGUF repositories on Hugging Face,
    # then one of its files. Prints "repo:quant" on stdout.
    local query choice repo i file size quant mark
    local -a repos=() files=() sizes=()

    while true; do

        echo >&2
        read -r -p "Search Hugging Face (e.g. qwen3, gemma, coder; Enter goes back): " query || return 1
        [[ -n "${query// /}" ]] || return 1

        info "Searching..." >&2
        mapfile -t repos < <(curl -fsSL -m 20 --get \
            --data-urlencode "search=$query" --data-urlencode "filter=gguf" \
            --data-urlencode "sort=downloads" --data-urlencode "limit=15" \
            "$HF_API/models" 2>/dev/null | jq -r '.[]?.id' 2>/dev/null)

        if [[ ${#repos[@]} -eq 0 ]]; then
            warning "Nothing found (or huggingface.co can't be reached)." >&2
            read -r -p "Exact name instead (repo:quant, e.g. MaziyarPanahi/Qwen3-4B-GGUF:Q4_K_M; Enter to search again): " repo || return 1
            repo="${repo// /}"
            [[ -n "$repo" ]] || continue
            echo "$repo"
            return 0
        fi

        {
            echo
            echo -e "${BOLD}Results for \"$query\"${RESET} ${DIM}(most downloaded first)${RESET}"
            echo
            for i in "${!repos[@]}"; do
                printf "  %2d  %s\n" "$((i + 1))" "${repos[$i]}"
            done
            echo
            echo "   0  Back"
            echo
        } >&2

        while true; do
            read -r -p "Select: " choice || return 1
            [[ "$choice" == "0" ]] && break
            [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#repos[@]} )) && break
            error "Invalid selection." >&2
        done
        [[ "$choice" == "0" ]] && continue

        repo="${repos[$((choice - 1))]}"
        info "Reading the files of $repo..." >&2

        # One GGUF per quantization (no projectors, no split parts).
        files=()
        sizes=()
        while IFS=$'\t' read -r file size; do
            files+=("$file")
            sizes+=("$size")
        done < <(curl -fsSL -m 20 "$HF_API/models/$repo?blobs=true" 2>/dev/null |
            jq -r '.siblings[]? | select(.rfilename | test("\\.gguf$"; "i"))
                   | select(.rfilename | test("mmproj|-0000[2-9]-of-"; "i") | not)
                   | [.rfilename, (.size // 0)] | @tsv' 2>/dev/null | head -n 20)

        if [[ ${#files[@]} -eq 0 ]]; then
            warning "No GGUF files found in $repo." >&2
            continue
        fi

        {
            echo
            echo -e "${BOLD}$repo${RESET}  ${DIM}($(( $(model_budget_mb) / 1024 )) GB for models)${RESET}"
            echo
            for i in "${!files[@]}"; do
                size="$(awk -v b="${sizes[$i]}" 'BEGIN { printf "%.1f", b / 1e9 }')"
                if [[ "${sizes[$i]}" == "0" ]]; then
                    mark="${DIM}?${RESET}"
                elif model_fits "$size"; then
                    mark="${GREEN}✓${RESET}"
                else
                    mark="${RED}✗${RESET}"
                fi
                printf "  %2d  %-50s %6s GB  %b\n" "$((i + 1))" "${files[$i]##*/}" "$size" "$mark"
            done
            echo
            echo "   0  Back"
            echo
        } >&2

        while true; do
            read -r -p "Select: " choice || return 1
            [[ "$choice" == "0" ]] && break
            if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#files[@]} )); then
                file="${files[$((choice - 1))]##*/}"
                # The quantization in the file name is the tag llama.cpp picks it by.
                quant="$(grep -oiE '(I?Q[0-9]_[A-Z0-9_]*[A-Z0-9]|Q[0-9]_[0-9]|MXFP4|BF16|F16|F32)' <<< "${file%.gguf}" | tail -n1)"
                if [[ -z "$quant" ]]; then
                    error "Can't tell the quantization of $file: pick another file." >&2
                    continue
                fi
                echo "$repo:$quant"
                return 0
            fi
            error "Invalid selection." >&2
        done

    done
}

search_localai_gallery() {

    # Interactive: LocalAI's gallery (its own API). Prints the name.
    local query choice i
    local -a names=() descs=()

    ensure_server_running >&2 || return 1

    while true; do

        echo >&2
        read -r -p "Search LocalAI's gallery (e.g. qwen, flux, coder; Enter goes back): " query || return 1
        [[ -n "${query// /}" ]] || return 1

        info "Searching..." >&2
        names=()
        descs=()
        while IFS=$'\t' read -r i choice; do
            names+=("$i")
            descs+=("$choice")
        done < <(API_TIMEOUT=60 server_api GET /models/available |
            jq -r --arg q "$query" '[.[]? | select(.name | test($q; "i"))] | .[:15][]
                | [.name, ((.description // "") | gsub("\\s+"; " ") | .[:60])] | @tsv' 2>/dev/null)

        if [[ ${#names[@]} -eq 0 ]]; then
            warning "Nothing found in LocalAI's gallery." >&2
            continue
        fi

        {
            echo
            echo -e "${BOLD}Results for \"$query\"${RESET}"
            echo
            for i in "${!names[@]}"; do
                printf "  %2d  %-40s %b%s%b" "$((i + 1))" "${names[$i]}" "$DIM" "${descs[$i]}" "$RESET"
                model_installed "${names[$i]}" && printf "  %b(installed)%b" "$DIM" "$RESET"
                echo
            done
            echo
            echo "   0  Back"
            echo
        } >&2

        while true; do
            read -r -p "Select: " choice || return 1
            [[ "$choice" == "0" ]] && break
            if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#names[@]} )); then
                echo "${names[$((choice - 1))]}"
                return 0
            fi
            error "Invalid selection." >&2
        done

    done
}

context_length() {
    get_setting CONTEXT "$CONTEXT_DEFAULT"
}

current_keep_alive() {
    get_setting KEEP_ALIVE "$KEEP_ALIVE_DEFAULT"
}

cpu_priority() {
    # low (default) | normal | high
    get_setting CPU_PRIORITY low
}

cpu_priority_label() {
    case "$(cpu_priority)" in
        normal) echo "Normal" ;;
        high)   echo "High" ;;
        *)      echo "Low" ;;
    esac
}

cpu_shares() {

    # Docker cpu_shares for each priority. On cgroup v2 Docker turns them
    # into a cpu.weight of ~20 / ~100 / ~500, against the default 100 of
    # every other service and container: Low gives way to all of them
    # while they need the CPU, and takes the whole CPU when they don't.
    case "$(cpu_priority)" in
        normal) echo 2600 ;;
        high)   echo 13100 ;;
        *)      echo 512 ;;
    esac
}

cpu_limit() {
    # Optional hard cap in threads; 0 = none (default).
    get_setting CPU_LIMIT 0
}

cpu_limit_label() {
    if [[ "$(cpu_limit)" == "0" ]]; then
        echo "none"
    else
        echo "$(cpu_limit) of $(nproc) threads"
    fi
}


ollama_pull_model() {

    # $1 = model. If the pull fails, offer to update Ollama: newer models
    # often can't be pulled by an older Ollama.
    local model="$1"

    ol pull "$model" && return 0

    echo
    warning "Could not download $model with Ollama $(ollama_version)."
    info "Check the name at https://ollama.com/library -- newer models also need a"
    info "recent Ollama."
    echo

    confirm "Update Ollama and try again?" || return 1
    update_server_image || return 1

    ol pull "$model"
}

model_size_gb() {
    # Download size of a model (GB): from the catalogue (or its last
    # check), else (Ollama) asked to Ollama's registry; empty when unknown.
    local entry srv use name size desc
    local -A checked=()
    model_checks_read checked
    for entry in "${MODEL_CATALOG[@]}"; do
        IFS='|' read -r srv use name size desc <<< "$entry"
        if [[ "$srv" == "$(server_kind)" && "$name" == "$1" ]]; then
            entry="${checked[$name]:-}"
            [[ "$entry" == ok\|?* ]] && size="${entry#ok|}"
            echo "$size"
            return 0
        fi
    done
    [[ "$(server_kind)" == "ollama" ]] && registry_size_gb "$1"
    return 0
}

catalog_entries() {
    # This server's catalogue lines for one use ($1), as "name|size|desc":
    # without the ones its source no longer has, with the size it has now.
    local entry srv use name size desc kind st
    local -A checked=()
    kind="$(server_kind)"
    model_checks_read checked
    for entry in "${MODEL_CATALOG[@]}"; do
        IFS='|' read -r srv use name size desc <<< "$entry"
        [[ "$srv" == "$kind" && "$use" == "$1" ]] || continue
        st="${checked[$name]:-}"
        [[ "$st" == "missing|"* ]] && ! model_installed "$name" && continue
        [[ "$st" == ok\|?* ]] && size="${st#ok|}"
        echo "$name|$size|$desc"
    done
}

# ------------------------------------------------------------
# Recommended models: models.list from the repository (cached in
# ai/cache), and a daily check that each one is still where it's
# downloaded from (hidden when it's gone), with its current size.
# ------------------------------------------------------------

model_cache_dir() {
    echo "$APP_DIR/cache"
}

model_list_line_ok() {

    # $1 = one line of models.list. Only plain names and descriptions:
    # they end up in menus, URLs and configuration files.
    local srv use name size desc src extra
    local desc_re="^[A-Za-z0-9 ,.+~()/'-]*\$"
    IFS='|' read -r srv use name size desc src extra <<< "$1"
    [[ -z "$extra" ]] || return 1
    [[ "$srv" =~ ^(ollama|llamacpp|localai|koboldcpp)$ ]] || return 1
    [[ "$use" =~ ^(chat|code|fast|vision)$ ]] || return 1
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]*$ && "$name" != *..* ]] || return 1
    [[ "$size" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    [[ "$desc" =~ $desc_re ]] || return 1
    case "$srv" in
        koboldcpp)
            [[ "$use" == "vision" ]] && kcpp_safe_name "$name" &&
                [[ "$src" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/[A-Za-z0-9._/-]+\.gguf$ && "$src" != *..* ]]
            ;;
        llamacpp) [[ -z "$src" && "$name" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+:[A-Za-z0-9_]+$ ]] ;;
        *)        [[ -z "$src" ]] ;;
    esac
}

model_list_valid_lines() {
    # $1 = file. Its usable lines; fails when there are too few of them
    # (not a model list).
    local line n=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "${line// /}" || "$line" == \#* ]] && continue
        model_list_line_ok "$line" || continue
        echo "$line"
        n=$((n + 1))
    done < "$1"
    (( n >= 5 ))
}

model_list_apply() {

    # $1 = file: its models replace the catalogue.
    local -a lines=()
    local line srv use name size desc src
    mapfile -t lines < <(model_list_valid_lines "$1") || return 1
    (( ${#lines[@]} >= 5 )) || return 1

    MODEL_CATALOG=()
    KOBOLDCPP_IMAGE_SOURCES=()
    for line in "${lines[@]}"; do
        IFS='|' read -r srv use name size desc src <<< "$line"
        MODEL_CATALOG+=("$srv|$use|$name|$size|$desc")
        [[ -n "$src" ]] && KOBOLDCPP_IMAGE_SOURCES+=("$name|$src")
    done
    kcpp_add_text_catalog
}

model_list_load() {
    # At start, no network: the newest of the last downloaded list and
    # the one next to the script (a git clone); else the built-in one.
    local f best=""
    for f in "$(model_cache_dir)/models.list" "$SCRIPT_DIR/models.list"; do
        [[ -f "$f" ]] || continue
        [[ -z "$best" || "$f" -nt "$best" ]] && best="$f"
    done
    [[ -n "$best" ]] && model_list_apply "$best"
    return 0
}

MODEL_LIST_FETCHED=""

model_list_refresh() {

    # Once per run: the latest list from the repository.
    [[ -z "$MODEL_LIST_FETCHED" ]] || return 0
    MODEL_LIST_FETCHED=1

    local dir tmp
    dir="$(model_cache_dir)"
    mkdir -p "$dir" 2>/dev/null || return 0
    tmp="$(mktemp "$dir/models.list.XXXXXX")" || return 0

    if curl -fsSL -m 8 -o "$tmp" "$MODEL_LIST_URL" 2>/dev/null &&
        model_list_valid_lines "$tmp" >/dev/null && model_list_apply "$tmp"; then
        mv -f "$tmp" "$dir/models.list"
    else
        rm -f "$tmp"
    fi
}

model_checks_read() {
    # $1 = name of an associative array: name -> "ok|GB" / "missing|"
    # for this server's models checked in the last MODEL_CHECK_HOURS.
    local -n _into="$1"
    local f kind now srv name st size when
    f="$(model_cache_dir)/models-checked"
    [[ -f "$f" ]] || return 0
    kind="$(server_kind)"
    now="$(date +%s)"
    while IFS='|' read -r srv name st size when; do
        [[ "$srv" == "$kind" && "$when" =~ ^[0-9]+$ ]] || continue
        (( now - when < MODEL_CHECK_HOURS * 3600 )) || continue
        _into["$name"]="$st|$size"
    done < "$f"
}

check_ollama_model() {

    # $1 = model[:tag] -> "ok|GB", "missing|" or "unknown|".
    local name="${1%%:*}" tag="latest" path out code bytes
    [[ "$1" == *:* ]] && tag="${1#*:}"
    [[ "$name" == */* ]] && path="$name" || path="library/$name"
    out="$(mktemp)"
    code="$(curl -sS -m 10 -o "$out" -w '%{http_code}' \
        -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
        "$OLLAMA_REGISTRY/v2/$path/manifests/$tag" 2>/dev/null)"
    bytes="$(jq -r '[.layers[]?.size] | add // empty | (. / 1e8 | round) / 10' "$out" 2>/dev/null)"
    rm -f "$out"
    case "$code" in
        200) [[ "$bytes" =~ ^[0-9]+(\.[0-9]+)?$ && "$bytes" != "0" ]] && echo "ok|$bytes" || echo "ok|" ;;
        404) echo "missing|" ;;
        *)   echo "unknown|" ;;
    esac
}

check_hf_model() {

    # $1 = "repo:quant" (all its files of that quantization) or
    # "repo/file" -> "ok|GB", "missing|" or "unknown|".
    local repo quant="" file="" out code bytes
    if [[ "$1" == *:* ]]; then
        repo="${1%%:*}"
        quant="${1##*:}"
    else
        repo="$(cut -d/ -f1-2 <<< "$1")"
        file="$(cut -d/ -f3- <<< "$1")"
    fi
    out="$(mktemp)"
    code="$(curl -sS -m 15 -o "$out" -w '%{http_code}' "$HF_API/models/$repo?blobs=true" 2>/dev/null)"
    if [[ -n "$quant" ]]; then
        bytes="$(jq -r --arg q "(^|[-_./])${quant}([-_.]|$)" '[.siblings[]?
            | select(.rfilename | test("\\.gguf$"; "i"))
            | select(.rfilename | test("mmproj"; "i") | not)
            | select(.rfilename | test($q; "i")) | .size // .lfs.size // 0]
            | if length == 0 then empty else (add / 1e8 | round) / 10 end' "$out" 2>/dev/null)"
    else
        bytes="$(jq -r --arg f "$file" '[.siblings[]? | select(.rfilename == $f)
            | .size // .lfs.size // 0] | if length == 0 then empty else (add / 1e8 | round) / 10 end' "$out" 2>/dev/null)"
    fi
    rm -f "$out"
    case "$code" in
        200)
            # (Size in GB, 0 when Hugging Face doesn't say.)
            if [[ "$bytes" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
                [[ "$bytes" == "0" ]] && echo "ok|" || echo "ok|$bytes"
            else
                echo "missing|"
            fi
            ;;
        401|404) echo "missing|" ;;
        *)       echo "unknown|" ;;
    esac
}

localai_gallery_names() {

    # LocalAI's gallery names, one per line (index downloaded once a day).
    local dir tmp
    dir="$(model_cache_dir)"
    if [[ ! -s "$dir/localai-gallery.names" ]] ||
        [[ -n "$(find "$dir/localai-gallery.names" -mmin +$((MODEL_CHECK_HOURS * 60)) 2>/dev/null)" ]]; then
        mkdir -p "$dir" 2>/dev/null
        tmp="$(mktemp "$dir/localai-gallery.XXXXXX")" || return 1
        if curl -fsSL -m 60 "$LOCALAI_GALLERY_INDEX" 2>/dev/null |
            sed -nE 's/^[[:space:]]*(- )?name: *"?([^"]+)"?[[:space:]]*$/\2/p' | sort -u > "$tmp" &&
            [[ "$(wc -l < "$tmp")" -gt 100 ]]; then
            mv -f "$tmp" "$dir/localai-gallery.names"
        else
            rm -f "$tmp"
        fi
    fi
    [[ -s "$dir/localai-gallery.names" ]] && cat "$dir/localai-gallery.names"
}

check_catalog_model() {
    # $1 = catalogue name of this server's model -> "ok|GB", "missing|"
    # or "unknown|" (can't tell now: it stays listed).
    local src
    case "$(server_kind)" in
        ollama)   check_ollama_model "$1" ;;
        llamacpp) check_hf_model "$1" ;;
        koboldcpp|ikllama)
            src="$(kcpp_source "$1")" || { echo "unknown|"; return 0; }
            check_hf_model "$src"
            ;;
        localai)
            if [[ ! -s "$(model_cache_dir)/localai-gallery.names" ]]; then
                echo "unknown|"
            elif grep -qxF "$1" "$(model_cache_dir)/localai-gallery.names"; then
                echo "ok|"
            else
                echo "missing|"
            fi
            ;;
        *) echo "unknown|" ;;
    esac
}

declare -A MODEL_CHECKED_RUN=()

model_checks_run() {

    # $1 = use. Checks the models of that use not checked lately (all at
    # once, in the background) and saves what it learns.
    local kind f tmpdir entry srv use name size desc i=0 line
    local -a todo=()
    local -A checked=()
    command -v jq >/dev/null 2>&1 || return 0
    kind="$(server_kind)"
    model_checks_read checked

    for entry in "${MODEL_CATALOG[@]}"; do
        IFS='|' read -r srv use name size desc <<< "$entry"
        [[ "$srv" == "$kind" && "$use" == "$1" ]] || continue
        [[ -n "${checked[$name]:-}" || -n "${MODEL_CHECKED_RUN[$kind|$name]:-}" ]] && continue
        todo+=("$name")
    done
    (( ${#todo[@]} > 0 )) || return 0

    info "Checking the list of models..." >&2
    mkdir -p "$(model_cache_dir)" 2>/dev/null || return 0
    f="$(model_cache_dir)/models-checked"
    tmpdir="$(mktemp -d)" || return 0

    [[ "$kind" == "localai" ]] && localai_gallery_names >/dev/null

    for name in "${todo[@]}"; do
        check_catalog_model "$name" > "$tmpdir/$i" &
        i=$((i + 1))
    done
    wait

    i=0
    for name in "${todo[@]}"; do
        MODEL_CHECKED_RUN["$kind|$name"]=1
        line="$(cat "$tmpdir/$i" 2>/dev/null)"
        i=$((i + 1))
        [[ "$line" == ok\|* || "$line" == missing\|* ]] || continue
        # Replace what was known about it.
        if [[ -f "$f" ]]; then
            awk -F'|' -v s="$kind" -v n="$name" '!($1 == s && $2 == n)' "$f" > "$f.tmp" && mv -f "$f.tmp" "$f"
        fi
        echo "$kind|$name|$line|$(date +%s)" >> "$f"
    done
    rm -rf "$tmpdir"
}

registry_size_gb() {

    # $1 = model[:tag]. Adds up the layers of its manifest in Ollama's
    # registry. Prints e.g. "3.4", or nothing when it can't be read.
    local name="${1%%:*}" tag path bytes
    tag="latest"
    [[ "$1" == *:* ]] && tag="${1#*:}"
    [[ "$name" == */* ]] && path="$name" || path="library/$name"

    command -v jq >/dev/null 2>&1 || return 0

    bytes="$(curl -fsSL -m 15 \
        -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
        "$OLLAMA_REGISTRY/v2/$path/manifests/$tag" 2>/dev/null |
        jq -r '[.layers[]?.size] | add // empty' 2>/dev/null)"

    [[ "$bytes" =~ ^[0-9]+$ ]] || return 0
    awk -v b="$bytes" 'BEGIN { printf "%.1f\n", b / 1000000000 }'
}

library_search() {
    # $1 = what to look for. Prints matching model names (max 15).
    curl -fsSL -m 15 --get --data-urlencode "q=$1" "$OLLAMA_SITE/search" 2>/dev/null |
        grep -oE 'href="/library/[A-Za-z0-9._-]+"' |
        sed -e 's|^href="/library/||' -e 's|"$||' |
        awk '!seen[$0]++' | head -n 15
}

library_tags() {

    # $1 = model name. Prints its main tags (sizes like 4b, latest...),
    # leaving out the alternative quantizations and cloud-only tags.
    local re
    re="$(printf '%s' "$1" | sed 's/[.]/\\./g')"

    curl -fsSL -m 15 "$OLLAMA_SITE/library/$1/tags" 2>/dev/null |
        grep -oE "href=\"/library/$re:[A-Za-z0-9._-]+\"" |
        sed -e "s|^href=\"/library/[^:]*:||" -e 's|"$||' |
        grep -viE '(fp16|bf16|fp8|q[0-9]|mxfp|nvfp|mlx|cloud)' |
        awk '!seen[$0]++' | head -n 15
}

search_library_model() {

    # Interactive (menus on stderr): search, pick a model, pick a size.
    # Prints "model:tag" on stdout; returns 1 to go back.
    local query choice name tag size mark i
    local -a names=() tags=()

    while true; do

        echo >&2
        read -r -p "Search ollama.com (e.g. qwen, coder, vision; Enter goes back): " query || return 1
        [[ -n "${query// /}" ]] || return 1

        info "Searching..." >&2
        mapfile -t names < <(library_search "$query")

        if [[ ${#names[@]} -eq 0 ]]; then
            warning "Nothing found (or ollama.com can't be reached)." >&2
            read -r -p "Exact model name instead (e.g. qwen3.5:4b, Enter to search again): " name || return 1
            name="${name// /}"
            [[ -n "$name" ]] || continue
            echo "$name"
            return 0
        fi

        {
            echo
            echo -e "${BOLD}Results for \"$query\"${RESET}"
            echo
            for i in "${!names[@]}"; do
                printf "  %2d  %s" "$((i + 1))" "${names[$i]}"
                installed_models | grep -q "^${names[$i]}:" && printf "  %b(installed)%b" "$DIM" "$RESET"
                echo
            done
            echo
            echo "   0  Back"
            echo
        } >&2

        while true; do
            read -r -p "Select: " choice || return 1
            [[ "$choice" == "0" ]] && break
            if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#names[@]} )); then
                break
            fi
            error "Invalid selection." >&2
        done
        [[ "$choice" == "0" ]] && continue

        name="${names[$((choice - 1))]}"

        info "Reading the sizes of $name..." >&2
        mapfile -t tags < <(library_tags "$name")

        # No tag list: the default version.
        if [[ ${#tags[@]} -eq 0 ]]; then
            echo "$name"
            return 0
        fi

        {
            echo
            echo -e "${BOLD}$name${RESET}  ${DIM}($(( $(model_budget_mb) / 1024 )) GB for models)${RESET}"
            echo
            for i in "${!tags[@]}"; do
                tag="${tags[$i]}"
                size="$(registry_size_gb "$name:$tag")"
                if [[ -z "$size" ]]; then
                    mark="${DIM}?${RESET}"
                    size="?"
                elif model_fits "$size"; then
                    mark="${GREEN}✓${RESET}"
                else
                    mark="${RED}✗${RESET}"
                fi
                printf "  %2d  %-28s %6s GB  %b" "$((i + 1))" "$name:$tag" "$size" "$mark"
                model_installed "$name:$tag" && printf "  %b(installed)%b" "$DIM" "$RESET"
                echo
            done
            echo
            echo "   0  Back"
            echo
        } >&2

        while true; do
            read -r -p "Select: " choice || return 1
            [[ "$choice" == "0" ]] && break
            if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#tags[@]} )); then
                echo "$name:${tags[$((choice - 1))]}"
                return 0
            fi
            error "Invalid selection." >&2
        done

    done
}

model_need_mb() {
    # RAM a model needs: its size + ~1.5 GB for the context.
    awk -v s="$1" 'BEGIN { printf "%d", (s + 1.5) * 1024 }'
}

model_budget_mb() {

    # RAM a model may use: total RAM minus a margin (RAM_RESERVE_PCT,
    # at least 2 GB) for the system and other services.
    local total reserve
    total="$(mem_total_mb)"
    reserve=$(( total * RAM_RESERVE_PCT / 100 ))
    (( reserve < 2048 )) && reserve=2048
    echo $(( total > reserve ? total - reserve : 0 ))
}

model_fits() {
    # $1 = size in GB. Fits in this machine (total RAM minus the margin).
    (( $(model_budget_mb) >= $(model_need_mb "$1") ))
}

recommended_model() {

    # $1 = use. First model of that use that fits; else the lightest.
    local name size desc last=""
    while IFS='|' read -r name size desc; do
        model_fits "$size" && { echo "$name"; return 0; }
        last="$name"
    done < <(catalog_entries "$1")
    echo "$last"
}

check_model_fits() {

    # $1 = model. Warns when it is too big for this machine (total RAM
    # minus the margin) and asks whether to go on.
    local size need budget
    size="$(model_size_gb "$1")"
    [[ -n "$size" ]] || return 0

    need="$(model_need_mb "$size")"
    budget="$(model_budget_mb)"

    (( budget >= need )) && return 0

    echo
    warning "$1 needs about $(( (need + 1023) / 1024 )) GB of RAM; this machine has"
    warning "$(( budget / 1024 )) GB for models ($(( $(mem_total_mb) / 1024 )) GB minus a margin for the system)."
    info "It would be very slow or fail to load. Pick a smaller model."
    echo
    confirm "Download it anyway?"
}

pick_use() {

    # Prints the chosen use key on stdout, or "other" (menu goes to stderr).
    local i key label choice
    local n=${#MODEL_USES[@]}

    {
        echo "What will you use it for?"
        echo
        for i in "${!MODEL_USES[@]}"; do
            IFS='|' read -r key label <<< "${MODEL_USES[$i]}"
            if [[ "$key" == "vision" ]]; then
                server_makes_images && label="Images (create and read pictures)" || label="Images (read pictures)"
            fi
            printf "  %d  %s\n" "$((i + 1))" "$label"
        done
        echo
        printf "  %d  %s\n" "$((n + 1))" "$(server_search_label)"
        echo
        echo "  0  Back"
        echo
    } >&2

    while true; do

        read -r -p "Select: " choice || return 1

        [[ "$choice" == "0" ]] && return 1

        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= n )); then
            IFS='|' read -r key label <<< "${MODEL_USES[$((choice - 1))]}"
            echo "$key"
            return 0
        fi

        [[ "$choice" == "$((n + 1))" ]] && { echo "other"; return 0; }

        error "Invalid selection." >&2

    done
}

pick_model() {

    # Prints the chosen model name on stdout (menus go to stderr).
    # $1 = prompt title. "0 Back" in the model list goes back to the
    # use menu; "0 Back" there returns 1 (nothing chosen).
    local use label key entry name size desc choice custom mark rec width
    local -a names=() lines=()

    while true; do

        echo >&2
        echo -e "${BOLD}${1:-Choose a model}${RESET}" >&2
        echo >&2

        use="$(pick_use)" || return 1
        names=()

        if [[ "$use" == "other" ]]; then
            custom="$(server_search_model)" || continue
            echo "$custom"
            return 0
        fi

        for entry in "${MODEL_USES[@]}"; do
            IFS='|' read -r key label <<< "$entry"
            [[ "$key" == "$use" ]] && break
        done

        model_list_refresh
        model_checks_run "$use"

        rec="$(recommended_model "$use")"
        mapfile -t lines < <(catalog_entries "$use")
        if [[ ${#lines[@]} -eq 0 ]]; then
            warning "No recommended models for this use right now: use \"$(server_search_label)\"." >&2
            continue
        fi
        [[ "$use" == "vision" ]] && label="Images"
        width=22
        for entry in "${lines[@]}"; do
            name="${entry%%|*}"
            (( ${#name} > width )) && width=${#name}
        done

        {
            echo
            local total free
            total="$(mem_total_mb)"
            free="$(mem_available_mb)"
            echo -e "${BOLD}$label${RESET}"
            echo -e "${DIM}RAM: $(( total / 1024 )) GB total · $(( (total - free) / 1024 )) GB in use now · $(( free / 1024 )) GB free · $(( $(model_budget_mb) / 1024 )) GB for models${RESET}"
            echo

            for entry in "${lines[@]}"; do
                IFS='|' read -r name size desc <<< "$entry"
                names+=("$name")

                if model_fits "$size"; then
                    mark="${GREEN}✓${RESET}"
                else
                    mark="${RED}✗${RESET}"
                fi

                printf "  %d  %-${width}s %5s GB  %b  %s" "${#names[@]}" "$name" "$size" "$mark" "$desc"
                [[ "$name" == "$rec" ]] && printf "  %b← recommended%b" "$GREEN" "$RESET"
                model_installed "$name" && printf "  %b(installed)%b" "$DIM" "$RESET"
                echo
            done

            echo
            echo "  0  Back"
            echo
            echo -e "${DIM}✓ fits in this machine (size + ~1.5 GB, keeping ${RAM_RESERVE_PCT}% of the RAM free)   ✗ too big${RESET}"
            echo -e "${DIM}Other services use RAM too: with them busy, prefer a model a step lighter.${RESET}"
            echo
        } >&2

        while true; do
            read -r -p "Select: " choice || return 1
            [[ "$choice" == "0" ]] && break          # back to "What for?"
            if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#names[@]} )); then
                echo "${names[$((choice - 1))]}"
                return 0
            fi
            error "Invalid selection." >&2
        done

    done
}

# ============================================================
# Tailscale (remote access, tailnet only)
# ============================================================

ts_installed() {
    command -v tailscale >/dev/null 2>&1
}

ts_running() {
    tailscale status --json 2>/dev/null | jq -e '.BackendState == "Running"' >/dev/null 2>&1
}

ts_dns_name() {
    tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//'
}

ts_serve_tcp() {

    # $1 = TCP port on the tailnet. Prints where it forwards to, if anything.
    tailscale serve status --json 2>/dev/null |
        jq -r --arg p "$1" '.TCP[$p].TCPForward // empty' 2>/dev/null |
        head -n1
}

ts_serve_proxy() {

    # $1 = HTTP(S) port on the tailnet. Prints where it proxies to, if anything.
    tailscale serve status --json 2>/dev/null |
        jq -r --arg p ":$1" '.Web // {} | to_entries[] | select(.key | endswith($p)) | .value.Handlers["/"].Proxy // empty' 2>/dev/null |
        head -n1
}

remote_enabled() {
    [[ "$(get_setting REMOTE 0)" == "1" ]]
}

remote_proto() {
    # Preferred protocol on the tailnet: http (default) | https.
    # Tailscale already encrypts everything (WireGuard); HTTPS adds a
    # certificate, which browsers need to install the chat as an app.
    get_setting REMOTE_PROTO http
}

serve_proto() {
    # Protocol of the tailscale serve entry that is actually active.
    get_setting SERVE_PROTO "$(remote_proto)"
}

default_serve_port() {
    # $1 = http | https. HTTP forwards the interface's own port as it is
    # (e.g. http://<tailscale IP or name>:3080).
    [[ "$1" == "https" ]] && echo 443 || ui_port
}

remote_url() {

    local name port proto
    name="$(ts_dns_name)"
    proto="$(serve_proto)"
    port="$(get_setting SERVE_PORT "$(default_serve_port "$proto")")"

    [[ -n "$name" ]] || return 1

    if [[ "$proto" == "https" && "$port" == "443" ]]; then
        echo "https://$name"
    else
        echo "$proto://$name:$port"
    fi
}

remote_ip_url() {

    # Same address by Tailscale IP (HTTP only: an HTTPS certificate is
    # only valid for the name).
    local ip port
    [[ "$(serve_proto)" == "http" ]] || return 1
    ip="$(tailscale ip -4 2>/dev/null | head -n1)"
    [[ -n "$ip" ]] || return 1
    port="$(get_setting SERVE_PORT "$(ui_port)")"

    echo "http://$ip:$port"
}

lan_enabled() {
    # Home network access: the interface listens on every
    # address of this machine, so it's reachable from the LAN and from
    # Tailscale by IP. Off: it only listens on 127.0.0.1 and Tailscale
    # forwards the port (tailnet only). MongoDB, Meilisearch and Ollama
    # always stay on 127.0.0.1.
    [[ "$(get_setting LAN 1)" == "1" ]]
}

ui_bind_host() {
    # Every address only with remote access on and Home network on;
    # remote access off always means this machine only.
    if remote_enabled && lan_enabled; then
        echo "0.0.0.0"
    else
        echo "127.0.0.1"
    fi
}

lan_ip() {
    # This machine's address on the home network (the default route's source).
    ip -4 route get 1.1.1.1 2>/dev/null |
        awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }'
}

lan_url() {
    local ip
    ip="$(lan_ip)"
    [[ -n "$ip" ]] || return 1
    echo "http://$ip:$(ui_port)"
}

env_set() {
    # $1 = env file, $2 = key, $3 = value: replaces the line or adds it.
    local file="$1" key="$2" value="$3" tmp
    [[ -f "$file" ]] || return 0
    if grep -q "^$key=" "$file"; then
        tmp="$(mktemp)"
        awk -v k="$key" -v v="$value" 'index($0, k "=") == 1 { print k "=" v; next } { print }' "$file" > "$tmp" &&
            cat "$tmp" > "$file"
        rm -f "$tmp"
    else
        echo "$key=$value" >> "$file"
    fi
}

remote_show_url() {
    # The address shown to the user: by Tailscale IP with HTTP (works
    # even where the name doesn't resolve), by name with HTTPS.
    remote_ip_url 2>/dev/null || remote_url
}

local_url() {
    echo "http://127.0.0.1:$(ui_port)"
}

install_tailscale() {

    info "Installing Tailscale via its official install script (tailscale.com)."
    warning "It adds Tailscale's own package repository and runs as root (curl | sh)."
    echo

    confirm_yes "Continue?" || return 1

    ensure_sudo_cached "Installing Tailscale" || return 1

    if ! curl -fsSL https://tailscale.com/install.sh | sh; then
        error "Tailscale install failed."
        return 1
    fi

    sudo systemctl enable --now tailscaled >/dev/null 2>&1
    success "Tailscale installed."
}

ensure_tailscale_up() {

    if ! ts_installed; then
        warning "Tailscale is not installed."
        install_tailscale || return 1
    fi

    if ! command -v jq >/dev/null 2>&1; then
        ensure_sudo_cached "Installing jq" || return 1
        pkg_install jq || return 1
    fi

    ts_running && return 0

    info "Tailscale is not connected: log in with the link it shows."
    ensure_sudo_cached "Connecting Tailscale" || return 1
    sudo tailscale up || { error "tailscale up failed."; return 1; }

    ts_running
}

enable_remote() {

    if ! is_installed; then
        error "Not installed yet. Run Setup > Install."
        return 1
    fi

    ensure_tailscale_up || return 1

    local target proto port alt current
    proto="$(remote_proto)"
    port="$(default_serve_port "$proto")"

    if [[ "$proto" == "http" ]] && lan_enabled; then

        # Home network on: the interface already listens on every address,
        # Tailscale's included -- no forward needed (drop an old one).
        if [[ "$(ts_serve_tcp "$port")" == "127.0.0.1:$port" ]]; then
            ensure_sudo_cached "Removing the Tailscale forward (not needed with Home network on)" || return 1
            sudo tailscale serve --tcp="$port" off >/dev/null 2>&1
        fi

        save_setting REMOTE 1
        save_setting SERVE_PROTO http
        save_setting SERVE_PORT "$port"

        # Listen on every address now (and LibreChat's links follow).
        write_interface_files "$(default_model)"
        compose up -d >/dev/null 2>&1 && wait_for_ui >/dev/null

        echo
        success "Available on your tailnet: $(remote_show_url)"
        lan_url >/dev/null && success "and on your home network: $(lan_url)"
        info "The browser shows \"Not secure\": it means no certificate. Through Tailscale"
        info "the connection is encrypted; on the home network it isn't."
        return 0
    fi

    if [[ "$proto" == "http" ]]; then

        # HTTP: Tailscale forwards the port as it is (TCP), so it answers
        # by IP and by name, but only on the
        # tailnet: the interface itself stays on 127.0.0.1, closed to the LAN.
        target="127.0.0.1:$port"
        current="$(ts_serve_tcp "$port")"
        if [[ -n "$current" && "$current" != "$target" ]]; then
            error "Tailscale port $port already forwards to $current. Check: sudo tailscale serve status"
            return 1
        fi

    else

        target="$(local_url)"
        alt=8443
        current="$(ts_serve_proxy "$port")"

        # The port already serves something else (another service): use the alternative.
        if [[ -n "$current" && "$current" != "$target" ]]; then
            warning "Tailscale HTTPS port $port already serves $current: using port $alt."
            port="$alt"
            current="$(ts_serve_proxy "$port")"
            if [[ -n "$current" && "$current" != "$target" ]]; then
                error "Port $alt is also in use ($current). Free one with: sudo tailscale serve status"
                return 1
            fi
        fi

    fi

    ensure_sudo_cached "Publishing $(ui_label) on your tailnet (tailscale serve)" || return 1

    local -a serve_args
    if [[ "$proto" == "http" ]]; then
        serve_args=(--bg --tcp="$port" "tcp://$target")
    else
        serve_args=(--bg --https="$port" "$target")
    fi

    if ! sudo tailscale serve "${serve_args[@]}"; then
        error "tailscale serve failed."
        if [[ "$proto" == "https" ]]; then
            info "If it says HTTPS is disabled: open https://login.tailscale.com/admin/dns,"
            info "enable MagicDNS and HTTPS Certificates, then try again."
        fi
        return 1
    fi

    save_setting REMOTE 1
    save_setting SERVE_PROTO "$proto"
    save_setting SERVE_PORT "$port"

    # LibreChat builds its links from DOMAIN_CLIENT / DOMAIN_SERVER (the
    # IP address when there is one: it works even where the name doesn't
    # resolve, e.g. Firefox with its own DNS); the files are rewritten and
    # the interface restarted when anything changed.
    write_interface_files "$(default_model)"
    compose up -d >/dev/null 2>&1 && wait_for_ui >/dev/null

    echo
    success "Available on your tailnet: $(remote_show_url)"
    info "Only devices logged into your Tailscale can open it."

    if [[ "$proto" == "https" ]]; then
        info "The first visit may take a few seconds while Tailscale creates the"
        info "HTTPS certificate."
    else
        info "The browser shows \"Not secure\": it means no certificate, the connection"
        info "is still encrypted by Tailscale."
    fi
}

serve_remove() {

    # Removes this script's tailscale serve entry (TCP forward, HTTPS or
    # the HTTP proxy of earlier versions), as saved in the settings.
    local port proto
    proto="$(serve_proto)"
    port="$(get_setting SERVE_PORT "$(default_serve_port "$proto")")"

    if ts_installed; then
        if [[ "$(ts_serve_tcp "$port")" == "127.0.0.1:$port" ]]; then
            ensure_sudo_cached "Removing $(ui_label) from your tailnet (tailscale serve)" || return 1
            sudo tailscale serve --tcp="$port" off >/dev/null 2>&1 ||
                warning "Could not remove the tailscale serve entry (check: sudo tailscale serve status)."
        elif [[ "$(ts_serve_proxy "$port")" == "$(local_url)" ]]; then
            # An HTTPS entry, or the HTTP one of earlier versions (port 80/8080).
            ensure_sudo_cached "Removing $(ui_label) from your tailnet (tailscale serve)" || return 1
            sudo tailscale serve --"$proto"="$port" off >/dev/null 2>&1 ||
                warning "Could not remove the tailscale serve entry (check: sudo tailscale serve status)."
        fi
    fi
}

disable_remote() {

    # $1 = --keep-down: don't restart the interface (Uninstall, or when
    # the caller restarts it itself).
    serve_remove || return 1

    save_setting REMOTE 0

    # Back to listening on 127.0.0.1 only (LibreChat's links follow).
    if is_installed && [[ "${1:-}" != "--keep-down" ]]; then
        write_interface_files "$(default_model)"
        compose up -d >/dev/null 2>&1
    fi

    success "Remote access disabled (still available on this machine at $(local_url))."
}

remote_sync() {

    # Keeps Tailscale's entry in line with the settings: moves the HTTP
    # proxy of earlier versions (port 80, answered by name only) to the
    # current setup, and adds/drops the TCP forward when Home network is
    # turned off/on. Runs from Network and Setup > Update; does nothing
    # when everything already matches.
    remote_enabled || return 0
    [[ "$(serve_proto)" == "http" ]] || return 0
    ts_installed && ts_running || return 0

    local port old tcp
    port="$(ui_port)"
    old="$(get_setting SERVE_PORT)"
    tcp="$(ts_serve_tcp "$port")"

    if [[ -n "$old" && "$old" != "$port" ]] ||
       { lan_enabled && [[ -n "$tcp" ]]; } ||
       { ! lan_enabled && [[ -z "$tcp" ]]; }; then
        info "Updating remote access..."
        serve_remove >/dev/null || return 1
        save_setting SERVE_PORT "$port"
        enable_remote
    fi
}

toggle_lan() {

    is_installed || { error "Not installed yet. Run Setup > Install."; return 1; }
    check_docker || return 1

    if lan_enabled; then
        echo "Home network: on -- the chat is reachable from your home network and"
        echo "from Tailscale."
        echo
        confirm "Turn it off (only through Tailscale)?" || return 0
        save_setting LAN 0
    else
        echo "Home network: off -- the chat is only reachable through Tailscale."
        echo
        echo "On: also from any device on your home network"
        echo "(http://$(lan_ip):$(ui_port)). It still needs a login; close sign-ups once"
        echo "your account exists. On the home network the connection isn't encrypted."
        echo
        confirm "Turn it on?" || return 0
        save_setting LAN 1
    fi

    if ! remote_enabled; then
        info "Saved. It applies when remote access is enabled (Network > Enable remote access)."
        return 0
    fi

    write_interface_files "$(default_model)"

    if ! compose up -d >/dev/null 2>&1 || ! wait_for_ui; then
        error "Couldn't restart $(ui_label) (see Server > Logs)."
        return 1
    fi

    if lan_enabled; then
        success "Home network on: $(lan_url)"
    else
        success "Home network off."
    fi

    # Tailscale access follows: no forward needed with it on, one without.
    remote_sync
}

switch_protocol() {

    local new
    [[ "$(remote_proto)" == "https" ]] && new="http" || new="https"

    echo "Current: $(remote_proto | tr '[:lower:]' '[:upper:]')"
    echo
    if [[ "$new" == "https" ]]; then
        echo "HTTPS: no \"Not secure\" warning, the chat can be installed as an app and"
        echo "the microphone works. Needs MagicDNS + HTTPS Certificates in Tailscale's"
        echo "admin panel; the machine name appears in public certificate logs."
    else
        echo "HTTP: no certificate needed. Still encrypted by Tailscale, but the browser"
        echo "shows \"Not secure\", it can't be installed as an app and the microphone"
        echo "doesn't work."
    fi
    echo

    confirm "Switch to ${new^^}?" || return 0

    local was_on=0
    if remote_enabled; then
        was_on=1
        disable_remote --keep-down >/dev/null || return 1
    fi

    save_setting REMOTE_PROTO "$new"
    save_setting SERVE_PROTO "$new"
    save_setting SERVE_PORT "$(default_serve_port "$new")"

    if [[ "$was_on" -eq 1 ]]; then
        enable_remote
    else
        success "Protocol: ${new^^} (used when remote access is enabled)."
    fi
}

# ============================================================
# Interface files (docker-compose.yml + config)
# ============================================================

ollama_service_yaml() {

    local uid gid z
    uid="$(id -u)"
    gid="$(id -g)"
    z="$(volume_label)"

    mkdir -p "$DATA_DIR/ollama"

    # Optional hard cap (Models > CPU limit), on top of the priority.
    local cap=""
    [[ "$(cpu_limit)" != "0" ]] && cap=$'\n'"    cpus: \"$(cpu_limit)\""

    cat <<EOF
  ollama:
    image: $(server_image)
    container_name: $OLLAMA_CONTAINER
$(server_net_yaml)
    user: "$uid:$gid"
    cpu_shares: $(cpu_shares)$cap
$(gpu_devices_yaml groups)
    environment:
      - OLLAMA_HOST=0.0.0.0:$OLLAMA_PORT
      - OLLAMA_KEEP_ALIVE=$(current_keep_alive)
      - OLLAMA_CONTEXT_LENGTH=$(context_length)
      - OLLAMA_MAX_LOADED_MODELS=1
      - OLLAMA_NUM_PARALLEL=1
      - HOME=/data
      - OLLAMA_MODELS=/data/models
    volumes:
      - ./data/ollama:/data$z
    restart: unless-stopped

EOF
}

server_net_yaml() {

    # The server in its own Docker network, its port published on
    # server_bind_host (127.0.0.1, or the home network when its own page
    # is the client). With a personal agent it also joins the agent's
    # isolated network, where the agent reaches it by name.
    echo "    ports:"
    echo "      - \"$(server_bind_host):$(server_port):$(server_internal_port)\""
    agent_networks_yaml
}

agent_networks_yaml() {
    # For the services the agent may reach: its network too.
    [[ -n "$(agent_kind)" ]] || return 0
    echo "    networks:"
    echo "      - default"
    echo "      - agent"
}

server_bind_host() {
    # Only when the server's own page is the client does it listen beyond
    # 127.0.0.1 (following Remote access / Home network); otherwise the
    # client is the only way in.
    if [[ "$(client_kind)" == "builtin" ]]; then
        ui_bind_host
    else
        echo "127.0.0.1"
    fi
}

common_limits_yaml() {
    # CPU priority (and optional hard cap) lines, indented for a service.
    echo "    cpu_shares: $(cpu_shares)"
    [[ "$(cpu_limit)" != "0" ]] && echo "    cpus: \"$(cpu_limit)\""
    return 0
}

gpu_devices_yaml() {

    # $1 = "groups" to also add the device groups (non-root containers).
    gpu_enabled || return 0

    if [[ "$(gpu_vendor)" == "nvidia" ]]; then
        # Through the NVIDIA Container Toolkit.
        cat <<EOF
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: all
              capabilities: [gpu]
EOF
        return 0
    fi

    echo "    devices:"
    echo "      - /dev/dri:/dev/dri"
    [[ "$(gpu_vendor)" == "amd" && -e /dev/kfd ]] && echo "      - /dev/kfd:/dev/kfd"

    if [[ "${1:-}" == "groups" ]]; then
        local gid
        echo "    group_add:"
        for gid in $(render_gids); do
            echo "      - \"$gid\""
        done
    fi
    return 0
}

llamacpp_service_yaml() {

    # Router mode (no model given): models are downloaded from Hugging
    # Face into ./data/llamacpp and loaded on demand, one at a time; after
    # "Keep in memory" without use it sleeps (frees the RAM).
    local uid gid z image
    uid="$(id -u)"
    gid="$(id -g)"
    z="$(volume_label)"
    image="$(server_image)"

    mkdir -p "$DATA_DIR/llamacpp"

    cat <<EOF
  llamacpp:
    image: $image
    container_name: $LLAMACPP_CONTAINER
$(server_net_yaml)
    user: "$uid:$gid"
$(common_limits_yaml)
$(gpu_devices_yaml groups)
    environment:
      - LLAMA_CACHE=/models
      - HOME=/models
      # In the environment, not the command line: the models it starts
      # inherit it, and it doesn't show in the host's process list.
      - LLAMA_API_KEY=$(server_api_key)
    command:
      - --host
      - "0.0.0.0"
      - --port
      - "$LLAMACPP_PORT"
      - --ctx-size
      - "$(context_length)"
      - --models-max
      - "1"
      - --sleep-idle-seconds
      - "$(keep_alive_seconds)"
    volumes:
      - ./data/llamacpp:/models$z
    restart: unless-stopped

EOF
}

localai_service_yaml() {

    # LocalAI starts as root only to prepare its folders, then runs as
    # this user (LOCALAI_UID/GID). One model loaded at a time; the
    # watchdog stops a model after "Keep in memory" without use.
    local uid gid z image auth=""
    uid="$(id -u)"
    gid="$(id -g)"
    z="$(volume_label)"
    image="$(server_image)"

    # Its own web page as the client: accounts (the first one is the
    # administrator; later sign-ups wait for approval).
    [[ "$(client_kind)" == "builtin" ]] && auth=$'\n'"      - LOCALAI_AUTH=true"

    mkdir -p "$DATA_DIR/localai/"{models,backends,data,configuration}

    cat <<EOF
  localai:
    image: $image
    container_name: $LOCALAI_CONTAINER
$(server_net_yaml)
    init: true
$(common_limits_yaml)
$(gpu_devices_yaml)
    environment:
      - LOCALAI_ADDRESS=0.0.0.0:$LOCALAI_PORT
      - LOCALAI_UID=$uid
      - LOCALAI_GID=$gid
      - LOCALAI_API_KEY=$(server_api_key)$auth
      - LOCALAI_MAX_ACTIVE_BACKENDS=1
      - LOCALAI_WATCHDOG_IDLE=true
      - LOCALAI_WATCHDOG_IDLE_TIMEOUT=$(current_keep_alive)
      - LOCALAI_CONTEXT_SIZE=$(context_length)
      - 'LOCALAI_GALLERIES=$LOCALAI_GALLERIES'
    volumes:
      - ./data/localai/models:/models$z
      - ./data/localai/backends:/backends$z
      - ./data/localai/data:/data$z
      - ./data/localai/configuration:/configuration$z
    restart: unless-stopped

EOF
}

koboldcpp_service_yaml() {

    # Router mode (admin mode with no model at start): a request naming
    # one of the files in /models loads it, one at a time, with the
    # options in /config/base.kcpps; after "Keep in memory" without use
    # it unloads. Only its own port is published (its router also opens
    # an internal one). Runs as root: its folders are mounted read-only.
    local ro=":ro"
    selinux_active && ro=":ro,z"
    kcpp_write_config

    cat <<EOF
  koboldcpp:
    image: $KOBOLDCPP_IMAGE
    container_name: $KOBOLDCPP_CONTAINER
$(server_net_yaml)
$(common_limits_yaml)
$(gpu_devices_yaml)
    environment:
      - KCPP_PASSWORD=$(server_api_key)
      - KCPP_ADMINPASSWORD=$(server_api_key)
      - KCPP_ARGS=--port $KOBOLDCPP_PORT --nomodel --admin --routermode --admindir /models --baseconfig /config/base.kcpps --adminunloadtimeout $(keep_alive_seconds) --quiet
    volumes:
      - ./data/koboldcpp/models:/models$ro
      - ./data/koboldcpp/pictures:/pictures$ro
      - ./data/koboldcpp/config:/config$ro
    restart: unless-stopped

EOF
}

ik_write_config() {

    # llama-swap's list: one entry per GGUF file, each started with
    # ik_llama.cpp's server when a request names it (one at a time) and
    # stopped after "Keep in memory" without use. It rereads this file
    # when it changes (-watch-config).
    local dir f ttl ctx entries=""
    dir="$DATA_DIR/ikllama"
    mkdir -p "$dir/config" "$dir/models"
    ttl="$(keep_alive_seconds)"
    (( ttl < 0 )) && ttl=0
    ctx="$(context_length)"

    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        entries+="  \"$f\":
    ttl: $ttl
    cmd: >
      /app/llama-server --model \"/models/$f\" --host 127.0.0.1 --port \${PORT}
      --ctx-size $ctx --parallel 1 --jinja -fa on
"
    done < <(kcpp_text_models)

    {
        echo "# Generated by ai-manager.sh -- changes are overwritten."
        echo "healthCheckTimeout: 1800"
        echo "logLevel: info"
        echo "startPort: 10001"
        if [[ -n "$entries" ]]; then
            echo "models:"
            printf '%s' "$entries"
        else
            echo "models: {}"
        fi
    } > "$dir/config/config.yaml.tmp"
    mv -f "$dir/config/config.yaml.tmp" "$dir/config/config.yaml"
}

ikllama_service_yaml() {

    # Its own image, built here (Setup > Update offers to rebuild it), so
    # "docker compose pull" leaves it alone. Runs as your user, models
    # and config read-only.
    local uid gid ro=":ro"
    uid="$(id -u)"
    gid="$(id -g)"
    selinux_active && ro=":ro,z"
    ik_write_config

    cat <<EOF
  ikllama:
    image: $IKLLAMA_IMAGE
    pull_policy: never
    container_name: $IKLLAMA_CONTAINER
$(server_net_yaml)
    user: "$uid:$gid"
$(common_limits_yaml)
    entrypoint: ["/app/llama-swap", "-config", "/config/config.yaml", "-watch-config", "-listen", ":$IKLLAMA_PORT"]
    volumes:
      - ./data/ikllama/models:/models$ro
      - ./data/ikllama/config:/config$ro
    restart: unless-stopped

EOF
}

ik_cpu_ok() {
    # Its build here: an x86-64 CPU with AVX2 (Intel since 2013's Haswell,
    # AMD since 2015's Excavator / every Ryzen). ARM (e.g. a Raspberry Pi)
    # isn't covered by its Docker recipe.
    [[ "$(uname -m)" == "x86_64" ]] && grep -qw avx2 /proc/cpuinfo 2>/dev/null
}

ik_cpu_signature() {
    # The CPU model and its instruction sets: what GGML_NATIVE builds for.
    local model flags
    model="$(grep -m1 '^model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2-)"
    flags="$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | tr ' ' '\n' | sort | tr -d '\n')"
    printf '%s|%s' "$model" "$flags" | sha256sum | cut -c1-16
}

ik_cpu_changed() {
    # Built for another CPU (the image or ai/ moved to another machine,
    # or the CPU was replaced): it may not even start here.
    local built
    built="$(get_setting IK_CPU)"
    [[ -n "$built" && "$built" != "$(ik_cpu_signature)" ]]
}

ik_build_image() {

    # Compiles ik_llama.cpp from its repository for this CPU (its own
    # recipe, docker/ik_llama-cpu.Containerfile, with llama-swap).
    # GGML_NATIVE detects this CPU at every build. Docker reuses earlier
    # build steps and the compiler cache when the code hasn't changed:
    # right on the same CPU, wrong on another one, so then the build
    # starts from scratch.
    local fresh=()
    if ik_cpu_changed || ! docker image inspect "$IKLLAMA_IMAGE" >/dev/null 2>&1; then
        fresh=(--no-cache --build-arg USE_CCACHE=false)
        ik_cpu_changed && info "This CPU isn't the one it was built for: building from scratch."
    fi

    info "Building ik_llama.cpp for this CPU: 15-30 minutes, the CPU at full"
    info "load meanwhile (other services slow down)."
    echo
    if ! docker build --target swap "${fresh[@]}" \
            --build-arg GGML_NATIVE=ON \
            --build-arg BUILDKIT_CONTEXT_KEEP_GIT_DIR=1 \
            -f docker/ik_llama-cpu.Containerfile \
            -t "$IKLLAMA_IMAGE" "$IKLLAMA_REPO"; then
        error "The build failed (see above)."
        return 1
    fi
    save_setting IK_CPU "$(ik_cpu_signature)"
    success "ik_llama.cpp built for this CPU."
}

server_service_yaml() {
    case "$(server_kind)" in
        llamacpp) llamacpp_service_yaml ;;
        localai)  localai_service_yaml ;;
        koboldcpp) koboldcpp_service_yaml ;;
        ikllama)  ikllama_service_yaml ;;
        *)        ollama_service_yaml ;;
    esac
}

server_openai_url() {
    # OpenAI-compatible address of the server, for the clients.
    echo "$(server_url)/v1"
}

server_client_key() {
    # Key the clients send ("ollama" is a placeholder: Ollama needs none).
    [[ "$(server_kind)" == "ollama" ]] && echo "ollama" || server_api_key
}

write_builtin_files() {

    # The server's own web page is the client: only the server runs.
    ensure_app_dir
    : > "$COMPOSE_FILE"
    chmod 600 "$COMPOSE_FILE"
    cat > "$COMPOSE_FILE" <<EOF
# Generated by ai-manager.sh -- changes are overwritten.
name: ai

services:
$(server_service_yaml)
$(websearch_services_yaml)
$(agent_service_yaml)
EOF
}

write_openwebui_files() {

    # $1 = default model. Host networking, listening on 127.0.0.1 only:
    # it reaches its Ollama on localhost and only Tailscale publishes it.
    local model="$1" port secret z
    port="$(ui_port)"
    z="$(volume_label)"

    secret="$(get_setting WEBUI_SECRET_KEY)"
    if [[ -z "$secret" ]]; then
        secret="$(random_hex 32)"
        save_setting WEBUI_SECRET_KEY "$secret"
    fi

    mkdir -p "$DATA_DIR/open-webui"

    # Ollama through its own API; the others through their
    # OpenAI-compatible one (LocalAI also makes pictures for it).
    local backend
    if [[ "$(server_kind)" == "ollama" ]]; then
        backend="OLLAMA_BASE_URL=$(server_url)
ENABLE_OPENAI_API=false"
    else
        backend="ENABLE_OLLAMA_API=false
ENABLE_OPENAI_API=true
OPENAI_API_BASE_URL=$(server_openai_url)
OPENAI_API_KEY=$(server_api_key)"
        if server_makes_images; then
            backend="$backend
ENABLE_IMAGE_GENERATION=true
IMAGE_GENERATION_ENGINE=openai
IMAGES_OPENAI_API_BASE_URL=$(server_openai_url)
IMAGES_OPENAI_API_KEY=$(server_api_key)"
        fi
    fi

    cat > "$APP_DIR/open-webui.env" <<EOF
HOST=$(ui_bind_host)
PORT=$port
$backend
WEBUI_SECRET_KEY=$secret
DEFAULT_MODELS=$model
ANONYMIZED_TELEMETRY=false
SCARF_NO_ANALYTICS=true
DO_NOT_TRACK=true
$(websearch_openwebui_env)
EOF
    chmod 600 "$APP_DIR/open-webui.env"

    ensure_app_dir
    : > "$COMPOSE_FILE"
    chmod 600 "$COMPOSE_FILE"
    cat > "$COMPOSE_FILE" <<EOF
# Generated by ai-manager.sh -- changes are overwritten.
name: ai

services:
$(server_service_yaml)
  open-webui:
    image: $OWUI_IMAGE
    container_name: ai-open-webui
    network_mode: host
    cpu_shares: $CLIENT_CPU_SHARES
    depends_on:
      - $(server_service)
    env_file: ./open-webui.env
    volumes:
      - ./data/open-webui:/app/backend/data$z
    restart: unless-stopped
$(websearch_services_yaml)
$(agent_service_yaml)
EOF
}

librechat_set_domain() {

    # $1 = public URL of LibreChat (Tailscale URL or local URL).
    local env="$APP_DIR/librechat.env" tmp
    [[ -f "$env" ]] || return 0

    # Session cookies "secure" (HTTPS only) only when the URL is HTTPS:
    # otherwise logging in over plain HTTP would loop back to the login page.
    local secure="false"
    [[ "$1" == https://* ]] && secure="true"

    grep -q '^SESSION_COOKIE_SECURE=' "$env" || echo "SESSION_COOKIE_SECURE=$secure" >> "$env"

    tmp="$(mktemp)"
    sed -e "s|^DOMAIN_CLIENT=.*|DOMAIN_CLIENT=$1|" \
        -e "s|^DOMAIN_SERVER=.*|DOMAIN_SERVER=$1|" \
        -e "s|^SESSION_COOKIE_SECURE=.*|SESSION_COOKIE_SECURE=$secure|" "$env" > "$tmp" && cat "$tmp" > "$env"
    rm -f "$tmp"
}

write_librechat_files() {

    # $1 = default model. Everything on host networking bound to
    # 127.0.0.1, on ports that don't clash with other services
    # (MongoDB 27018, Meilisearch 7701). No RAG / vector database:
    # it would take RAM the models need.
    local model="$1" port uid gid z domain meili
    port="$(ui_port)"
    uid="$(id -u)"
    gid="$(id -g)"
    z="$(volume_label)"

    if remote_enabled && remote_url >/dev/null 2>&1; then
        domain="$(remote_ip_url 2>/dev/null || remote_url)"
    else
        domain="$(local_url)"
    fi

    mkdir -p "$DATA_DIR/librechat/"{mongo,meili,images,uploads,logs,data,skill}

    if [[ ! -f "$APP_DIR/librechat.env" ]]; then
        meili="$(random_hex 16)"
        cat > "$APP_DIR/librechat.env" <<EOF
HOST=$(ui_bind_host)
PORT=$port
TRUST_PROXY=1
NO_INDEX=true
MONGO_URI=mongodb://127.0.0.1:$LC_MONGO_PORT/LibreChat
DOMAIN_CLIENT=$domain
DOMAIN_SERVER=$domain
SESSION_COOKIE_SECURE=$( [[ "$domain" == https://* ]] && echo true || echo false )
ENDPOINTS=custom
CREDS_KEY=$(random_hex 32)
CREDS_IV=$(random_hex 16)
JWT_SECRET=$(random_hex 32)
JWT_REFRESH_SECRET=$(random_hex 32)
SEARCH=true
MEILI_NO_ANALYTICS=true
MEILI_HOST=http://127.0.0.1:$LC_MEILI_PORT
MEILI_MASTER_KEY=$meili
ALLOW_EMAIL_LOGIN=true
ALLOW_REGISTRATION=true
ALLOW_SOCIAL_LOGIN=false
ALLOW_SOCIAL_REGISTRATION=false
ALLOW_PASSWORD_RESET=false
ALLOW_UNVERIFIED_EMAIL_LOGIN=true
MIN_PASSWORD_LENGTH=1
LIBRECHAT_TEMP_CREDENTIALS_PATH=/app/data/.env.temp
EOF
        chmod 600 "$APP_DIR/librechat.env"
    else
        librechat_set_domain "$domain"
        env_set "$APP_DIR/librechat.env" HOST "$(ui_bind_host)"
        # Shortest password LibreChat allows (its default is 8; 0 means 8).
        env_set "$APP_DIR/librechat.env" MIN_PASSWORD_LENGTH 1
        meili="$(grep -E '^MEILI_MASTER_KEY=' "$APP_DIR/librechat.env" | cut -d= -f2-)"
    fi

    # MongoDB asks for a password once librechat_secure_mongo has set
    # one (MONGO_PASSWORD in librechat.env); until then, no auth.
    local mongo_auth="--noauth"
    grep -q '^MONGO_PASSWORD=' "$APP_DIR/librechat.env" && mongo_auth="--auth"

    # KoboldCpp also lists its own commands as models: give LibreChat
    # just the installed ones (refreshed after a download or removal).
    local models="[\"$model\"]" fetch=true
    if [[ "$(server_kind)" == "koboldcpp" ]]; then
        fetch=false
        models="$(kcpp_text_models | jq -Rsc --arg d "$model" 'split("\n") | map(select(length > 0))
            | (map(select(. == $d)) + map(select(. != $d)))')"
        [[ "$models" == "[]" ]] && models="[\"$model\"]"
    fi

    cat > "$APP_DIR/librechat.yaml" <<EOF
# Generated by ai-manager.sh -- changes are overwritten.
version: 1.3.19
cache: true

endpoints:
  custom:
    - name: "$(server_label)"
      apiKey: "$(server_client_key)"
      baseURL: "$(server_openai_url)/"
      models:
        default: $models
        fetch: $fetch
      titleConvo: true
      titleModel: "current_model"
      summarize: false
      modelDisplayLabel: "$(server_label)"
$(websearch_librechat_yaml)
EOF

    ensure_app_dir
    : > "$COMPOSE_FILE"
    chmod 600 "$COMPOSE_FILE"
    cat > "$COMPOSE_FILE" <<EOF
# Generated by ai-manager.sh -- changes are overwritten.
name: ai

services:
$(server_service_yaml)
  librechat:
    image: $LC_IMAGE
    container_name: ai-librechat
    network_mode: host
    cpu_shares: $CLIENT_CPU_SHARES
    user: "$uid:$gid"
    depends_on:
      - $(server_service)
      - mongodb
      - meilisearch
    env_file: ./librechat.env
    stop_grace_period: 75s
    volumes:
      - ./librechat.env:/app/.env:ro$z
      - ./librechat.yaml:/app/librechat.yaml:ro$z
      - ./data/librechat/images:/app/client/public/images$z
      - ./data/librechat/uploads:/app/uploads$z
      - ./data/librechat/logs:/app/logs$z
      - ./data/librechat/data:/app/data$z
      - ./data/librechat/skill:/app/skill$z
    restart: unless-stopped

  mongodb:
    image: $MONGO_IMAGE
    container_name: ai-librechat-mongo
    network_mode: host
    cpu_shares: $CLIENT_CPU_SHARES
    user: "$uid:$gid"
    command: mongod $mongo_auth --bind_ip 127.0.0.1 --port $LC_MONGO_PORT
    volumes:
      - ./data/librechat/mongo:/data/db$z
    restart: unless-stopped

  meilisearch:
    image: $MEILI_IMAGE
    container_name: ai-librechat-meili
    network_mode: host
    cpu_shares: $CLIENT_CPU_SHARES
    user: "$uid:$gid"
    environment:
      - MEILI_HTTP_ADDR=127.0.0.1:$LC_MEILI_PORT
      - MEILI_NO_ANALYTICS=true
      - MEILI_MASTER_KEY=$meili
    volumes:
      - ./data/librechat/meili:/meili_data$z
    restart: unless-stopped
$(websearch_services_yaml)
$(agent_service_yaml)
EOF
}

write_interface_files() {
    # $1 = default model
    case "$(client_kind)" in
        openwebui) write_openwebui_files "$1" ;;
        builtin)   write_builtin_files ;;
        *)         write_librechat_files "$1" ;;
    esac
}

mongo_exec() {
    # Runs mongosh's JavaScript ($1) in LibreChat's MongoDB.
    docker exec ai-librechat-mongo mongosh --quiet --port "$LC_MONGO_PORT" --eval "$1"
}

mongo_exec_stdin() {
    # Same, with the JavaScript on stdin (one statement per line): for
    # code holding a password, which would otherwise show in the
    # process list.
    docker exec -i ai-librechat-mongo mongosh --quiet --port "$LC_MONGO_PORT"
}

wait_for_mongo() {
    local i
    for i in $(seq 1 30); do
        mongo_exec 'db.runCommand({ ping: 1 }).ok' 2>/dev/null | grep -q 1 && return 0
        sleep 2
    done
    return 1
}

librechat_secure_mongo() {

    # LibreChat's MongoDB only listens on 127.0.0.1, but without a
    # password any program on this machine could read every chat and
    # account. Creates a "librechat" user (owner of LibreChat's
    # database only) and switches LibreChat to it; MongoDB itself is
    # switched to --auth by the next write_interface_files + up.
    # Nothing to do for Open WebUI, or when it's already done.
    # Existing data is kept: the user is added to the running database.
    [[ "$(ui_kind)" == "librechat" ]] || return 0
    local env="$APP_DIR/librechat.env" pass tmp
    [[ -f "$env" ]] || return 0
    grep -q '^MONGO_PASSWORD=' "$env" && return 0

    info "Protecting LibreChat's database with a password..."

    # The database as it is now (no password yet).
    compose up -d mongodb >/dev/null 2>&1
    if ! wait_for_mongo; then
        warning "LibreChat's database didn't answer: it stays without a password for now"
        warning "(Setup > Update tries again)."
        return 1
    fi

    pass="$(random_hex 24)"     # hex only: safe in the URI and in JavaScript

    if ! mongo_exec_stdin 2>/dev/null <<EOF | grep -q '^ok$'; then
const a = db.getSiblingDB('admin'); if (a.getUser('librechat')) { a.updateUser('librechat', { pwd: '$pass' }); } else { a.createUser({ user: 'librechat', pwd: '$pass', roles: [ { role: 'dbOwner', db: 'LibreChat' } ] }); } print('ok');
EOF
        warning "Couldn't create the database user: it stays without a password for now"
        warning "(Setup > Update tries again)."
        return 1
    fi

    tmp="$(mktemp)"
    sed "s|^MONGO_URI=.*|MONGO_URI=mongodb://librechat:$pass@127.0.0.1:$LC_MONGO_PORT/LibreChat?authSource=admin|" \
        "$env" > "$tmp" && cat "$tmp" > "$env"
    rm -f "$tmp"
    echo "MONGO_PASSWORD=$pass" >> "$env"

    success "Database protected with a password (your chats and accounts are kept)."
}

registration_open() {
    grep -q '^ALLOW_REGISTRATION=true' "$APP_DIR/librechat.env" 2>/dev/null
}

toggle_registration() {

    # LibreChat: who can create an account. Open at install so you can
    # create yours; close it afterwards.
    case "$(client_kind)" in
        openwebui)
            info "Open WebUI: the first account is the administrator; later sign-ups"
            info "wait for the administrator's approval (Admin Panel > Users)."
            return 0
            ;;
        builtin)
            if [[ "$(server_kind)" == "localai" ]]; then
                info "LocalAI: the first account is the administrator; later sign-ups wait"
                info "for its approval (Administration > Users, where it can also invite)."
            else
                info "$(server_label) has no accounts: its page and API ask for the API key"
                info "(Server > Status)."
            fi
            return 0
            ;;
    esac

    is_installed || { error "Not installed yet. Run Setup > Install."; return 1; }
    check_docker || return 1

    local env="$APP_DIR/librechat.env" new tmp

    if registration_open; then
        echo "New accounts: open -- anyone who can reach the chat can sign up."
        echo
        confirm_yes "Close sign-ups (existing accounts keep working)?" || return 0
        new=false
    else
        echo "New accounts: closed -- only existing accounts can log in."
        echo
        confirm "Open sign-ups (e.g. to create an account for someone)?" || return 0
        new=true
    fi

    tmp="$(mktemp)"
    sed "s|^ALLOW_REGISTRATION=.*|ALLOW_REGISTRATION=$new|" "$env" > "$tmp" && cat "$tmp" > "$env"
    rm -f "$tmp"

    if compose up -d >/dev/null 2>&1 && wait_for_ui; then
        if [[ "$new" == "false" ]]; then
            success "Sign-ups closed."
        else
            success "Sign-ups open. Close them again once the account is created."
        fi
    else
        error "Couldn't restart LibreChat (see Server > Logs)."
    fi
}

default_model() {
    get_setting DEFAULT_MODEL "$(recommended_model chat)"
}

wait_for_ui() {

    # The first start of Open WebUI takes a while (it prepares its
    # database and downloads a small model for document search).
    # A server's own page may answer with an error code before it has a
    # model (or without the key): any answer means it's up.
    local i code
    for i in $(seq 1 90); do
        if [[ "$(client_kind)" == "builtin" ]]; then
            code="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 "$(local_url)" 2>/dev/null)"
            [[ -n "$code" && "$code" != "000" ]] && return 0
        else
            curl -fsS -o /dev/null "$(local_url)" 2>/dev/null && return 0
        fi
        sleep 2
    done
    return 1
}

# ============================================================
# SECTION: server
# ============================================================

ui_state() {
    is_installed || { echo "missing"; return; }
    container_state "$(ui_container)"
}

print_status_lines() {

    local ver loaded url

    # Server
    if ! is_installed; then
        echo -e "Server      ${DIM}○ NOT INSTALLED${RESET}"
    elif server_running; then
        ver="$(server_version)"
        [[ -n "$ver" ]] && ver="${ver#v}" && ver="v$ver"
        loaded="$(server_loaded_models | paste -sd, -)"
        if [[ -n "$loaded" ]]; then
            echo -e "Server      ${GREEN}● ONLINE${RESET}  $(server_label) $ver  ${DIM}in RAM: $loaded${RESET}"
        elif [[ "$(server_kind)" == "localai" ]]; then
            echo -e "Server      ${GREEN}● ONLINE${RESET}  $(server_label) $ver"
        else
            echo -e "Server      ${GREEN}● ONLINE${RESET}  $(server_label) $ver  ${DIM}no model in RAM${RESET}"
        fi
    else
        echo -e "Server      ${RED}● OFFLINE${RESET}  $(server_label)"
    fi

    # Client
    if ! is_installed; then
        echo -e "Interface   ${DIM}○ NOT INSTALLED${RESET}"
    elif [[ "$(client_kind)" == "builtin" ]]; then
        echo -e "Interface   ${GREEN}●${RESET} $(ui_label)"
    else
        case "$(ui_state)" in
            running) echo -e "Interface   ${GREEN}● ONLINE${RESET}  $(ui_label)" ;;
            restarting) echo -e "Interface   ${YELLOW}● RESTARTING${RESET}  $(ui_label)" ;;
            *)       echo -e "Interface   ${RED}● OFFLINE${RESET}  $(ui_label)" ;;
        esac
    fi

    # Remote access
    if is_installed; then
        if remote_enabled && url="$(remote_show_url 2>/dev/null)"; then
            echo -e "Remote      ${GREEN}●${RESET} $url"
        else
            echo -e "Remote      ${DIM}○ off (only $(local_url) on this machine)${RESET}"
        fi
    fi
}

start_server() {

    header "Start"

    is_installed || { error "Not installed yet. Run Setup > Install."; pause; return 1; }
    check_docker || { pause; return 1; }
    ensure_server_running || { pause; return 1; }

    info "Starting $(server_label) and $(ui_label)..."
    if compose up -d; then
        wait_for_ui && success "$(ui_label) is running." ||
            warning "$(ui_label) started but isn't answering yet (see Logs)."
    else
        error "Could not start $(ui_label)."
    fi

    pause
}

stop_server() {

    header "Stop"

    is_installed || { error "Not installed yet."; pause; return 1; }
    check_docker || { pause; return 1; }

    info "Stopping $(server_label) and $(ui_label)..."
    compose stop && success "Stopped: their RAM is free for other services."

    pause
}

restart_server() {

    header "Restart"

    is_installed || { error "Not installed yet."; pause; return 1; }
    check_docker || { pause; return 1; }
    ensure_server_running || { pause; return 1; }

    compose restart && wait_for_ui && success "$(ui_label) restarted."

    pause
}

status_server() {

    header "Status"

    print_status_lines

    echo
    echo -e "${BOLD}Memory${RESET}"
    echo "  Free RAM:     $(mem_available_mb) MB of $(mem_total_mb) MB"
    echo "  Keep in RAM:  $(current_keep_alive) after the last message"
    echo "  Context:      $(context_length) tokens"
    echo "  CPU priority: $(cpu_priority_label)"
    echo "  CPU limit:    $(cpu_limit_label)"
    server_gpu_capable && echo "  GPU ($(gpu_label)): $(gpu_enabled && echo on || echo off)"

    if [[ "$(server_kind)" != "ollama" ]]; then
        echo
        echo -e "${BOLD}API key${RESET} ${DIM}(for apps that connect to $(server_label))${RESET}"
        echo "  $(server_api_key)"
    fi

    if server_running; then
        echo
        echo -e "${BOLD}Models${RESET}"
        server_models_table
    fi

    local -a ids=()
    if is_installed && check_docker >/dev/null 2>&1; then
        mapfile -t ids < <(compose ps -q 2>/dev/null)
        if [[ ${#ids[@]} -gt 0 ]]; then
            echo
            echo -e "${BOLD}Containers${RESET}"
            docker stats --no-stream --format '  {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "${ids[@]}" 2>/dev/null
        fi
    fi

    pause
}

logs_server() {

    is_installed || { header "Logs"; error "Not installed yet."; pause; return 1; }
    check_docker || { pause; return 1; }

    header "Logs"
    echo "1  Everything"
    echo "2  $(server_label)"
    echo
    echo "0  Back"
    echo

    local choice
    read -r -p "Select: " choice || return

    case "$choice" in
        1) info "Ctrl+C to exit."; compose logs -f --tail 100 ;;
        2) info "Ctrl+C to exit."; compose logs -f --tail 100 "$(server_service)" ;;
        *) return ;;
    esac
}

server_menu() {

    local choice

    while true; do

        header "Server"

        print_status_lines

        echo
        echo "  1  Start"
        echo "  2  Stop"
        echo "  3  Restart"
        echo "  4  Status"
        echo "  5  Logs"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) start_server ;;
            2) stop_server ;;
            3) restart_server ;;
            4) status_server ;;
            5) logs_server ;;
            0) return ;;
            *) invalid_selection ;;
        esac

    done
}

server_usage() {
    echo "Usage: $(basename "$0") server [start|stop|restart|status|logs]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  start          start the server and the web page"
    echo "  stop           stop both (frees their RAM)"
    echo "  restart        restart both"
    echo "  status         server, web page, models and memory"
    echo "  logs           follow the live logs"
}

server_dispatch() {

    case "${1:-menu}" in
        menu)    server_menu ;;
        start)   start_server ;;
        stop)    stop_server ;;
        restart) restart_server ;;
        status)  status_server ;;
        logs)    logs_server ;;
        -h|--help|help) server_usage ;;
        *)
            error "Unknown command: $1"
            echo
            server_usage
            exit 1
            ;;
    esac
}

# ============================================================
# SECTION: models
# ============================================================

models_ready() {
    is_installed || { error "Not installed yet. Run Setup > Install."; return 1; }
    ensure_server_running
}

print_models() {

    local list
    list="$(server_models_table)"

    if [[ -n "$list" ]]; then
        echo -e "${BOLD}Installed${RESET}"
        echo "$list"
    else
        echo -e "${DIM}No models installed.${RESET}"
    fi
}

refresh_client_models() {
    # KoboldCpp + LibreChat: LibreChat gets the list of models from this
    # script, so it restarts with the new one (a few seconds).
    [[ "$(server_kind)" == "koboldcpp" && "$(client_kind)" == "librechat" ]] || return 0
    write_interface_files "$(default_model)"
    compose restart librechat >/dev/null 2>&1
    return 0
}

models_download() {

    # $1 = model (optional, from the CLI)
    header "Download model"

    models_ready || { pause; return 1; }

    local model="${1:-}"
    if [[ -z "$model" ]]; then
        model="$(pick_model "Choose a model to download")" || return 0
    fi

    check_model_fits "$model" || return 0

    echo
    info "Downloading $model..."
    if server_pull_model "$model"; then
        success "$model ready. It appears in $(ui_label) (reload the page)."
        # The default chat model: this one if there's none yet, or the
        # saved one isn't installed (e.g. its download failed).
        if ! model_makes_images "$model"; then
            local current
            current="$(get_setting DEFAULT_MODEL)"
            if [[ -z "$current" ]] || ! installed_models | grep -qxF "$current"; then
                save_setting DEFAULT_MODEL "$model"
                write_interface_files "$model"
                [[ "$(client_kind)" == "librechat" && "$(server_kind)" != "koboldcpp" ]] &&
                    compose restart librechat >/dev/null 2>&1
            fi
        fi
        refresh_client_models
    else
        error "Could not download $model."
    fi

    pause
}

models_remove() {

    # $1 = model (optional, from the CLI)
    header "Remove model"

    models_ready || { pause; return 1; }

    local model="${1:-}" i choice
    local -a models=()

    if [[ -z "$model" ]]; then

        mapfile -t models < <(installed_models)

        if [[ ${#models[@]} -eq 0 ]]; then
            info "No models installed."
            pause
            return 0
        fi

        for i in "${!models[@]}"; do
            echo "  $((i + 1))  ${models[$i]}"
        done
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || return
        [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#models[@]} )) || return 0
        model="${models[$((choice - 1))]}"

    elif ! installed_models | grep -qxF "$model"; then
        error "$model is not installed."
        return 1
    fi

    confirm "Remove $model?" || return 0

    if server_rm_model "$model"; then
        success "$model removed."
        [[ "$(get_setting DEFAULT_MODEL)" == "$model" ]] &&
            save_setting DEFAULT_MODEL "$(installed_models | head -n1)"
        refresh_client_models
    else
        error "Could not remove $model."
    fi

    pause
}

models_test() {

    header "Test model"

    models_ready || { pause; return 1; }

    local -a models=()
    local i choice model

    mapfile -t models < <(installed_models)

    if [[ ${#models[@]} -eq 0 ]]; then
        info "No models installed."
        pause
        return 0
    fi

    for i in "${!models[@]}"; do
        echo "  $((i + 1))  ${models[$i]}"
    done
    echo
    echo "  0  Back"
    echo

    read -r -p "Select: " choice || return
    [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#models[@]} )) || return 0
    model="${models[$((choice - 1))]}"

    echo
    if model_makes_images "$model"; then
        info "Loading $model and making a small picture (the first time takes a while)..."
    else
        info "Loading $model and asking a short question (the first load takes a moment)..."
    fi
    echo
    server_test_model "$model"

    pause
}

models_keep_alive() {

    header "Keep in memory"

    models_ready || { pause; return 1; }

    echo "How long a model stays in RAM after the last message. Shorter frees"
    echo "RAM for other services sooner; longer avoids the wait to load it again."
    echo
    echo "Current: $(current_keep_alive)"
    echo
    echo "  1  1 minute"
    echo "  2  5 minutes (default)"
    echo "  3  15 minutes"
    echo "  4  1 hour"
    echo
    echo "  0  Back"
    echo

    local choice keep
    read -r -p "Select: " choice || return

    case "$choice" in
        1) keep="1m" ;;
        2) keep="5m" ;;
        3) keep="15m" ;;
        4) keep="1h" ;;
        *) return 0 ;;
    esac

    save_setting KEEP_ALIVE "$keep"
    apply_server_settings && success "Models leave RAM after $keep without use."
    pause
}

models_context() {

    header "Context size"

    models_ready || { pause; return 1; }

    echo "How much of the conversation the model keeps in mind (in tokens,"
    echo "~0.75 words each). More context remembers longer chats but takes"
    echo "more RAM, especially with the large models."
    echo
    echo "Current: $(context_length)"
    echo
    echo "  1  4K     lightest"
    echo "  2  8K     (default)"
    echo "  3  16K"
    echo "  4  32K    long chats and documents, light models only"
    echo
    echo "  0  Back"
    echo

    local choice ctx
    read -r -p "Select: " choice || return

    case "$choice" in
        1) ctx=4096 ;;
        2) ctx=8192 ;;
        3) ctx=16384 ;;
        4) ctx=32768 ;;
        *) return 0 ;;
    esac

    save_setting CONTEXT "$ctx"
    apply_server_settings && success "Context: $ctx tokens."
    pause
}

models_cpu_priority() {

    header "CPU priority"

    is_installed || { error "Not installed yet. Run Setup > Install."; pause; return 1; }
    check_docker || { pause; return 1; }

    echo "Who gets the CPU first when several services need it at once."
    echo "When nothing else is busy, the server always uses the whole CPU."
    echo
    echo "Current: $(cpu_priority_label)"
    echo
    echo "  1  Low      gives way to everything else (default)"
    echo "  2  Normal   shares the CPU equally"
    echo "  3  High     goes first; other services may slow down while it writes"
    echo
    echo "  0  Back"
    echo

    local choice level
    read -r -p "Select: " choice || return

    case "$choice" in
        1) level="low" ;;
        2) level="normal" ;;
        3) level="high" ;;
        *) return 0 ;;
    esac

    save_setting CPU_PRIORITY "$level"
    apply_server_settings && success "CPU priority: $(cpu_priority_label)."
    pause
}

models_cpu_limit() {

    header "CPU limit"

    is_installed || { error "Not installed yet. Run Setup > Install."; pause; return 1; }
    check_docker || { pause; return 1; }

    local total choice
    total="$(nproc 2>/dev/null || echo 2)"

    echo "Optional hard cap on the CPU threads the server may use, even when the"
    echo "rest of the server is idle (this machine has $total). Usually not needed:"
    echo "CPU priority already makes it give way to other services."
    echo
    echo "Current: $(cpu_limit_label)"
    echo

    read -r -p "Threads (1-$total, 0 = no limit, Enter keeps the current): " choice || return

    [[ -z "$choice" ]] && return 0

    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice > total )); then
        error "Enter a number from 0 to $total."
        pause
        return 1
    fi

    save_setting CPU_LIMIT "$choice"
    apply_server_settings && success "CPU limit: $(cpu_limit_label)."
    pause
}

gpu_api() {
    # How this server talks to the graphics card.
    case "$(gpu_vendor):$(server_kind)" in
        nvidia:*)                         echo "CUDA" ;;
        *:llamacpp|*:koboldcpp)           echo "Vulkan" ;;
        amd:*)                            echo "ROCm" ;;
        *)                                echo "oneAPI" ;;
    esac
}

gpu_intro() {
    # What the GPU option does on this machine.
    case "$(gpu_vendor)" in
        nvidia)
            echo "$(server_label) can run the models on the NVIDIA card (CUDA): much faster"
            echo "than the CPU, as long as the model fits in the card's memory."
            ;;
        amd)
            echo "$(server_label) can run the models on the AMD card ($(gpu_api)):"
            echo "faster than the CPU. Older or integrated AMD graphics may not be supported;"
            echo "if models fail to load, turn it off."
            ;;
        *)
            echo "$(server_label) can use the Intel graphics ($(gpu_api)): mostly the"
            echo "wait before the answer starts gets shorter. Experimental on integrated"
            echo "graphics: if models fail to load or it isn't faster, turn it off."
            ;;
    esac
    echo
}

models_gpu() {

    header "GPU ($(gpu_label))"

    is_installed || { error "Not installed yet. Run Setup > Install."; pause; return 1; }
    check_docker || { pause; return 1; }

    if ! server_gpu_capable; then
        error "$(server_label) can't use this machine's graphics ($(gpu_label))."
        pause
        return 1
    fi

    gpu_intro
    echo "Current: $(gpu_enabled && echo on || echo off)"
    echo

    if gpu_enabled; then
        confirm "Turn it off (CPU only)?" || return 0
        save_setting GPU 0
    else
        confirm "Turn it on?" || return 0
        ensure_gpu_ready || { pause; return 1; }
        save_setting GPU 1
    fi

    info "Switching the $(server_label) image (it may download)..."
    write_interface_files "$(default_model)"
    if compose pull "$(server_service)" >/dev/null 2>&1 && apply_server_settings; then
        success "GPU $(gpu_enabled && echo on || echo off). Try Models > Test to compare."
    fi
    pause
}

models_menu() {

    local choice

    while true; do

        header "Models"

        if server_running; then
            print_models
        else
            echo -e "Server      ${RED}● OFFLINE${RESET}  $(server_label)"
        fi

        echo
        echo "  1  Download"
        echo "  2  Remove"
        echo "  3  Test"
        echo
        echo "  4  Keep in memory"
        echo "  5  Context size"
        echo "  6  CPU priority"
        echo "  7  CPU limit"
        server_gpu_capable && echo "  8  GPU: $(gpu_label) (on/off)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) models_download ;;
            2) models_remove ;;
            3) models_test ;;
            4) models_keep_alive ;;
            5) models_context ;;
            6) models_cpu_priority ;;
            7) models_cpu_limit ;;
            8) if server_gpu_capable; then models_gpu; else invalid_selection; fi ;;
            0) return ;;
            *) invalid_selection ;;
        esac

    done
}

models_usage() {
    echo "Usage: $(basename "$0") models [list|pull <model>|rm <model>|test|keep|context|priority|cpu|gpu]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  list           installed models"
    echo "  pull [model]   download a model (menu without a name)"
    echo "  rm [model]     remove a model"
    echo "  test           quick question to a model, with its speed"
    echo "  keep           how long a model stays in RAM"
    echo "  context        how much of the chat the model keeps in mind"
    echo "  priority       CPU priority against other services"
    echo "  cpu            optional cap on CPU threads"
    echo "  gpu            use the graphics card on/off (NVIDIA, AMD, Intel)"
}

models_dispatch() {

    case "${1:-menu}" in
        menu) models_menu ;;
        list) models_ready >/dev/null && print_models ;;
        pull) models_download "${2:-}" ;;
        rm)   models_remove "${2:-}" ;;
        test) models_test ;;
        keep) models_keep_alive ;;
        context)  models_context ;;
        priority) models_cpu_priority ;;
        cpu)  models_cpu_limit ;;
        gpu)  models_gpu ;;
        -h|--help|help) models_usage ;;
        *)
            error "Unknown command: $1"
            echo
            models_usage
            exit 1
            ;;
    esac
}

# ============================================================
# SECTION: network
# ============================================================

network_status() {

    if ! ts_installed; then
        echo -e "Tailscale   ${DIM}○ NOT INSTALLED${RESET}"
    elif ts_running; then
        echo -e "Tailscale   ${GREEN}● CONNECTED${RESET}  $(ts_dns_name)"
    else
        echo -e "Tailscale   ${RED}● DISCONNECTED${RESET}"
    fi

    if remote_enabled && remote_url >/dev/null 2>&1; then
        echo -e "Remote      ${GREEN}●${RESET} $(remote_show_url)"
    else
        echo -e "Remote      ${DIM}○ off${RESET}"
    fi

    if ! remote_enabled; then
        echo -e "Home        ${DIM}○ off (remote access is off)${RESET}"
    elif lan_enabled; then
        echo -e "Home        ${GREEN}●${RESET} $(lan_url 2>/dev/null || echo "on")"
    else
        echo -e "Home        ${DIM}○ off (only through Tailscale)${RESET}"
    fi

    echo -e "Protocol    $(remote_proto | tr '[:lower:]' '[:upper:]')"
    echo -e "Local       $(local_url)"

    if [[ "$(ui_kind)" == "librechat" ]] && is_installed; then
        if registration_open; then
            echo -e "Sign-ups    ${YELLOW}● open${RESET}  ${DIM}(close them once your account exists)${RESET}"
        else
            echo -e "Sign-ups    ${GREEN}● closed${RESET}"
        fi
    fi
}

network_menu() {

    local choice

    # Earlier versions' HTTP address: move it to the new one (asks for
    # sudo, so it runs here in the open, not inside a pipe).
    local before
    before="$(get_setting SERVE_PORT)"
    remote_sync
    [[ "$(get_setting SERVE_PORT)" != "$before" ]] && pause

    while true; do

        header "Network"

        network_status

        echo
        echo "  1  Enable remote access"
        echo "  2  Disable remote access"
        echo
        echo "  3  Home network (on/off)"
        echo "  4  Protocol (HTTP/HTTPS)"
        echo "  5  Sign-ups (open/closed)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) header "Enable remote access"; enable_remote; pause ;;
            2) header "Disable remote access"; disable_remote; pause ;;
            3) header "Home network"; toggle_lan; pause ;;
            4) header "Protocol"; switch_protocol; pause ;;
            5) header "Sign-ups"; toggle_registration; pause ;;
            0) return ;;
            *) invalid_selection ;;
        esac

    done
}

network_usage() {
    echo "Usage: $(basename "$0") network [enable|disable|home|protocol|signups|status]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  enable         publish the interface on your tailnet (HTTP by default)"
    echo "  disable        stop publishing it"
    echo "  home           home network access on/off"
    echo "  protocol       switch between HTTP and HTTPS"
    echo "  signups        open or close new LibreChat accounts"
    echo "  status         Tailscale and the access URLs"
}

network_dispatch() {

    case "${1:-menu}" in
        menu)    network_menu ;;
        enable)  enable_remote ;;
        disable) disable_remote ;;
        home)     toggle_lan ;;
        protocol) switch_protocol ;;
        signups)  toggle_registration ;;
        status)  network_status ;;
        -h|--help|help) network_usage ;;
        *)
            error "Unknown command: $1"
            echo
            network_usage
            exit 1
            ;;
    esac
}

# ============================================================
# SECTION: agents
# ============================================================

# ------------------------------------------------------------
# Web search for agents: a private SearXNG (metasearch: asks Google,
# Bing, DuckDuckGo... without tracking) on 127.0.0.1. LibreChat reaches
# it through an MCP server (tools "search the web" and "read a page",
# all local); Open WebUI asks SearXNG directly. Off by default.
# ------------------------------------------------------------

websearch_enabled() {
    [[ "$(get_setting WEB_SEARCH)" == "1" && "$(client_kind)" != "builtin" ]]
}

websearch_url() {
    echo "http://127.0.0.1:$SEARXNG_PORT"
}

write_searxng_settings() {

    # Its settings: SearXNG's defaults plus JSON answers (the chat apps
    # need them), no rate limiter (only this machine uses it) and a
    # secret key of its own. Kept once written.
    local dir="$DATA_DIR/searxng" key
    mkdir -p "$dir"
    [[ -f "$dir/settings.yml" ]] && return 0

    key="$(random_hex 32)"
    cat > "$dir/settings.yml" <<YAML
# Written by ai-manager.sh once; yours to edit.
use_default_settings: true

server:
  secret_key: "$key"
  limiter: false
  image_proxy: false
  public_instance: false

search:
  formats:
    - html
    - json
YAML
    chmod 644 "$dir/settings.yml"
}

websearch_services_yaml() {

    # SearXNG (+ the MCP server for LibreChat and OpenClaw) in their own
    # network, published on 127.0.0.1 only, Low CPU priority. Its
    # settings file is mounted read-only (it stays yours, not the
    # container's).
    searxng_needed || return 0
    local z
    z="$(volume_label)"
    write_searxng_settings

    cat <<YAML

  searxng:
    image: $SEARXNG_IMAGE
    container_name: ai-searxng
    ports:
      - "127.0.0.1:$SEARXNG_PORT:8080"
$(agent_networks_yaml)
    cpu_shares: $CLIENT_CPU_SHARES
    environment:
      - SEARXNG_BASE_URL=$(websearch_url)/
      - FORCE_OWNERSHIP=false
    volumes:
      - ./data/searxng/settings.yml:/etc/searxng/settings.yml:ro$( [[ -n "$z" ]] && echo ",z")
    cap_drop:
      - ALL
    cap_add:
      - CHOWN
      - SETGID
      - SETUID
    restart: unless-stopped
YAML

    mcp_needed || return 0

    cat <<YAML

  mcp-searxng:
    image: $MCP_SEARXNG_IMAGE
    container_name: ai-mcp-searxng
    ports:
      - "127.0.0.1:$MCP_SEARXNG_PORT:3000"
$(agent_networks_yaml)
    cpu_shares: $CLIENT_CPU_SHARES
    depends_on:
      - searxng
    environment:
      - SEARXNG_URL=http://searxng:8080
      - MCP_HTTP_PORT=3000
      - MCP_HTTP_HOST=0.0.0.0
    restart: unless-stopped
YAML
}

websearch_librechat_yaml() {
    # LibreChat's MCP server entry (agents and the chat's tool menu).
    websearch_enabled || return 0
    cat <<YAML

mcpSettings:
  allowedAddresses:
    - "127.0.0.1:$MCP_SEARXNG_PORT"

mcpServers:
  web-search:
    type: streamable-http
    title: "Web search"
    description: "Searches the web with a private SearXNG and reads pages"
    url: "http://127.0.0.1:$MCP_SEARXNG_PORT/mcp"
    timeout: 60000
    chatMenu: true
YAML
}

websearch_openwebui_env() {
    # 3 results, no embedding step (quicker on CPU).
    websearch_enabled || return 0
    cat <<ENV
ENABLE_WEB_SEARCH=true
WEB_SEARCH_ENGINE=searxng
SEARXNG_QUERY_URL=$(websearch_url)/search?q=<query>
WEB_SEARCH_RESULT_COUNT=3
BYPASS_WEB_SEARCH_EMBEDDING_AND_RETRIEVAL=true
ENV
}

websearch_state() {
    docker inspect -f '{{.State.Status}}' ai-searxng 2>/dev/null
}

toggle_web_search() {

    is_installed || { error "Not installed. Run Setup > Install."; return 1; }
    check_docker || return 1

    if [[ "$(client_kind)" == "builtin" ]]; then
        error "Agents and web search need LibreChat or Open WebUI as the interface."
        return 1
    fi

    local p
    if websearch_enabled; then
        save_setting WEB_SEARCH 0
        info "Turning web search off..."
    else
        # Unless they're ours, already running for the agent.
        local ours
        ours="$(docker ps --format '{{.Names}}' 2>/dev/null)"
        for p in "$SEARXNG_PORT:ai-searxng" "$MCP_SEARXNG_PORT:ai-mcp-searxng"; do
            grep -qx "${p#*:}" <<< "$ours" && continue
            if port_in_use "${p%%:*}"; then
                error "Port ${p%%:*} is in use by another program: web search needs it."
                return 1
            fi
        done
        save_setting WEB_SEARCH 1
        info "Turning web search on (downloads SearXNG the first time)..."
    fi

    write_interface_files "$(default_model)"
    if ! compose up -d --remove-orphans >/dev/null 2>&1; then
        error "Could not apply the change: check Server > Logs."
        return 1
    fi
    [[ "$(client_kind)" == "librechat" ]] && compose restart librechat >/dev/null 2>&1

    if ! websearch_enabled; then
        searxng_needed || docker rmi "$SEARXNG_IMAGE" >/dev/null 2>&1
        mcp_needed || docker rmi "$MCP_SEARXNG_IMAGE" >/dev/null 2>&1
        success "Web search off$( searxng_needed && echo " in the chat (the agent keeps it)")."
        return 0
    fi

    success "Web search on (private SearXNG, only on this machine)."
    echo
    if [[ "$(client_kind)" == "librechat" ]]; then
        echo "In LibreChat:"
        echo "  - Chat: pick \"Web search\" in the tools (MCP) menu under the message box."
        echo "  - Agents: side panel > Agents > create one, choose $(server_label) and a"
        echo "    model, and add the \"Web search\" MCP tools."
    else
        echo "In Open WebUI: turn on \"Web Search\" under the + button of each chat."
        if [[ -f "$DATA_DIR/open-webui/webui.db" ]]; then
            echo
            warning "Open WebUI keeps the settings it started with. If the toggle doesn't"
            warning "appear: Admin Panel > Settings > Web Search > on, engine \"searxng\","
            warning "Query URL $(websearch_url)/search?q=<query>"
        fi
    fi
    echo
    echo "Best with models that use tools well: gpt-oss 20B or Qwen3.6 35B-A3B."
    [[ "$(server_kind)" == "koboldcpp" ]] &&
        warning "KoboldCpp's tool use is limited: agents may not call the tools."
    return 0
}

# ------------------------------------------------------------
# Personal agent (optional): ZeroClaw, OpenClaw or Hermes in its own
# container, talking to this machine's server and searching with the
# private SearXNG. You chat with it on Telegram or WhatsApp (it
# connects out: no port is opened). It runs as your user, sees only
# ./data/agent, and only your account can talk to it.
# ------------------------------------------------------------

agent_kind() {
    # "" (none) | zeroclaw | openclaw | hermes
    get_setting AGENT
}

agent_label() {
    case "$(agent_kind)" in
        zeroclaw) echo "ZeroClaw" ;;
        openclaw) echo "OpenClaw" ;;
        hermes)   echo "Hermes" ;;
        *)        echo "none" ;;
    esac
}

agent_model() {
    # The chat's default model unless one was chosen for the agent (one
    # model in RAM for both).
    get_setting AGENT_MODEL "$(default_model)"
}

agent_context() {
    # Agents send long instructions and tool lists: at least 16K (Hermes
    # asks for 64K with local models).
    local ctx min=16384
    [[ "$(agent_kind)" == "hermes" ]] && min=65536
    ctx="$(context_length)"
    (( ctx < min )) && ctx=$min
    echo "$ctx"
}

agent_state() {
    docker inspect -f '{{.State.Status}}' ai-agent 2>/dev/null
}

searxng_needed() {
    websearch_enabled || [[ -n "$(agent_kind)" ]]
}

mcp_needed() {
    # The MCP server: LibreChat's web search, and OpenClaw's.
    { websearch_enabled && [[ "$(client_kind)" == "librechat" ]]; } ||
        [[ "$(agent_kind)" == "openclaw" || "$(agent_kind)" == "hermes" ]]
}

# Inside the agent's isolated network, everything goes by service name.
agent_server_url() {
    echo "http://$(server_service):$(server_internal_port)"
}

agent_openai_url() {
    echo "$(agent_server_url)/v1"
}

AGENT_SEARXNG_URL="http://searxng:8080"
AGENT_MCP_URL="http://mcp-searxng:3000/mcp"
AGENT_PROXY_URL="http://agent-proxy:3128"

agent_proxy_env_yaml() {
    # The agent's way out to Telegram, WhatsApp and the web; its own
    # services go direct.
    cat <<YAML
      - HTTP_PROXY=$AGENT_PROXY_URL
      - HTTPS_PROXY=$AGENT_PROXY_URL
      - http_proxy=$AGENT_PROXY_URL
      - https_proxy=$AGENT_PROXY_URL
      - NO_PROXY=$(server_service),searxng,mcp-searxng,localhost,127.0.0.1
      - no_proxy=$(server_service),searxng,mcp-searxng,localhost,127.0.0.1
      - NODE_USE_ENV_PROXY=1
YAML
}

write_agent_proxy_config() {

    # Squid: only web ports (80, and 443 for HTTPS), never a private
    # address (home network, Tailscale, Docker, this machine), checked
    # after the name is resolved. Nothing cached or logged.
    local dir="$DATA_DIR/agent-proxy"
    mkdir -p "$dir"
    cat > "$dir/squid.conf" <<CONF
# Generated by ai-manager.sh -- changes are overwritten.
http_port 3128

acl private_dst dst 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.168.0.0/16 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4
acl private_dst dst ::/128 ::1 ::ffff:0:0/96 64:ff9b::/96 2001::/32 2002::/16 fc00::/7 fe80::/10 ff00::/8
acl web_ports port 80 443
acl SSL_ports port 443
acl CONNECT method CONNECT

http_access deny private_dst
http_access deny !web_ports
http_access deny CONNECT !SSL_ports
http_access allow all

cache deny all
access_log none
via off
forwarded_for delete
CONF
    chmod 644 "$dir/squid.conf"
}

agent_proxy_service_yaml() {
    local z
    z="$(volume_label)"
    write_agent_proxy_config
    cat <<YAML

  agent-proxy:
    image: $AGENT_PROXY_IMAGE
    container_name: ai-agent-proxy
    networks:
      - default
      - agent
    cpu_shares: $CLIENT_CPU_SHARES
    volumes:
      - ./data/agent-proxy/squid.conf:/etc/squid/squid.conf:ro$( [[ -n "$z" ]] && echo ",z")
    restart: unless-stopped
YAML
}

write_agent_env() {

    # Secrets for the agent container (mode 600): server key, Telegram
    # bot token, OpenClaw's gateway token.
    local env="$APP_DIR/agent.env" token key
    token="$(get_setting TELEGRAM_TOKEN)"
    key="$(server_api_key)"

    : > "$env"
    chmod 600 "$env"

    if [[ "$(agent_kind)" == "hermes" ]]; then
        # Hermes reads its own .env (written by hermes_configure).
        echo "HERMES_UID=$(id -u)" >> "$env"
        echo "HERMES_GID=$(id -g)" >> "$env"
    elif [[ "$(agent_kind)" == "zeroclaw" ]]; then
        {
            echo "SEARXNG_INSTANCE_URL=$AGENT_SEARXNG_URL"
            [[ "$(server_kind)" != "ollama" ]] &&
                echo "ZEROCLAW_providers__models__$(zeroclaw_slot)__home__api_key=$key"
            if [[ -n "$token" ]]; then
                echo "ZEROCLAW_channels__telegram__home__bot_token=$token"
                echo "ZEROCLAW_channels__telegram__home__enabled=true"
            fi
        } >> "$env"
    else
        local gw
        gw="$(get_setting OPENCLAW_GATEWAY_TOKEN)"
        if [[ -z "$gw" ]]; then
            gw="$(random_hex 32)"
            save_setting OPENCLAW_GATEWAY_TOKEN "$gw"
        fi
        {
            echo "OPENCLAW_GATEWAY_TOKEN=$gw"
            echo "OLLAMA_API_KEY=ollama-local"
            [[ -n "$token" ]] && echo "TELEGRAM_BOT_TOKEN=$token"
        } >> "$env"
    fi
}

zeroclaw_slot() {
    # ZeroClaw's provider family for this server.
    case "$(server_kind)" in
        ollama)   echo "ollama" ;;
        llamacpp) echo "llamacpp" ;;
        *)        echo "custom" ;;
    esac
}

zeroclaw_server_uri() {
    [[ "$(server_kind)" == "ollama" ]] && agent_server_url || agent_openai_url
}

write_zeroclaw_config() {

    # Written once: ZeroClaw adds your Telegram pairing to it. What
    # changes later (server, model, keys) goes in as environment
    # overrides, which win at startup.
    local dir="$DATA_DIR/agent/.zeroclaw"
    mkdir -p "$dir" "$DATA_DIR/agent/data" "$DATA_DIR/agent/workspace"
    [[ -f "$dir/config.toml" ]] && return 0

    cat > "$dir/config.toml" <<TOML
schema_version = 4
# Written by ai-manager.sh once. The server, model and keys come from
# ai/agent.env and ai/docker-compose.yml (environment overrides).

[gateway]
host = "127.0.0.1"
port = $ZEROCLAW_PORT
require_pairing = true

[providers.models.ollama.home]
uri = "http://ollama:$OLLAMA_PORT"
model = "$(agent_model)"
timeout_secs = 900

[providers.models.llamacpp.home]
uri = "http://llamacpp:$LLAMACPP_PORT/v1"
model = "$(agent_model)"
timeout_secs = 900

[providers.models.custom.home]
uri = "$(agent_openai_url)"
model = "$(agent_model)"
native_tools = true
timeout_secs = 900

[web_search]
enabled = true
search_provider = "searxng"
searxng_instance_url = "$AGENT_SEARXNG_URL"

[channels.telegram.home]
enabled = false

[agents.main]
model_provider = "$(zeroclaw_slot).home"
risk_profile = "main"
runtime_profile = "main"
channels = ["telegram.home"]

[runtime_profiles.main]

# Supervised: these run on their own; anything else asks on Telegram;
# risky commands and files outside its workspace are blocked.
[risk_profiles.main]
level = "supervised"
workspace_only = true
auto_approve = ["file_read", "memory_recall", "memory_store", "web_search_tool", "web_fetch", "calculator", "glob_search", "content_search", "weather"]
TOML
    chmod 600 "$dir/config.toml"
}

write_openclaw_config() {

    # Regenerated on every change (its Telegram pairings live in its
    # own store, not here).
    local dir="$DATA_DIR/agent/.openclaw" model ctx provider
    mkdir -p "$dir" "$DATA_DIR/agent/workspace"
    model="$(agent_model)"
    ctx="$(agent_context)"

    if [[ "$(server_kind)" == "ollama" ]]; then
        provider="$(jq -n --arg url "$(agent_server_url)" --arg m "$model" --argjson ctx "$ctx" '{
            ollama: { baseUrl: $url, apiKey: "ollama-local", api: "ollama", timeoutSeconds: 900,
                      models: [ { id: $m, name: $m, input: ["text"], contextTokens: $ctx,
                                  params: { num_ctx: $ctx } } ] } }')"
        model="ollama/$model"
    else
        provider="$(jq -n --arg url "$(agent_openai_url)" --arg key "$(server_api_key)" \
                          --arg m "$model" --argjson ctx "$ctx" '{
            local: { baseUrl: $url, apiKey: $key, api: "openai-completions", timeoutSeconds: 900,
                     models: [ { id: $m, name: $m, input: ["text"], contextWindow: $ctx } ] } }')"
        model="local/$model"
    fi

    # WhatsApp: only your number; with your own number (no second one)
    # you talk to it in your chat with yourself.
    local wa_num wa_self
    wa_num="$(get_setting WHATSAPP_NUMBER)"
    wa_self="$( [[ "$(get_setting WHATSAPP_OWN)" == "1" ]] && echo true || echo false)"

    jq -n --argjson providers "$provider" --arg model "$model" \
          --argjson port "$OPENCLAW_PORT" \
          --arg mcp "$AGENT_MCP_URL" --arg proxy "$AGENT_PROXY_URL" \
          --arg wa "$wa_num" --argjson waself "$wa_self" \
          --argjson tg "$( [[ -n "$(get_setting TELEGRAM_TOKEN)" ]] && echo true || echo false)" '{
        gateway: { mode: "local", bind: "loopback", port: $port, auth: { mode: "token" } },
        models: { mode: "merge", providers: $providers },
        agents: { defaults: { model: { primary: $model }, workspace: "/data/workspace" } },
        channels: ({ telegram: { enabled: $tg, dmPolicy: "pairing", proxy: $proxy } }
            + (if $wa != "" then { whatsapp: { dmPolicy: "allowlist", allowFrom: [$wa],
                                               groupPolicy: "allowlist", groupAllowFrom: [$wa],
                                               selfChatMode: $waself } } else {} end)),
        mcp: { servers: { websearch: { url: $mcp, transport: "streamable-http", enabled: true } } }
    }' > "$dir/openclaw.json"
    chmod 600 "$dir/openclaw.json"
}

agent_service_yaml() {

    # Isolated: the agent is only on the "agent" network, which Docker
    # marks internal (no way out). There it reaches the server, SearXNG
    # and the MCP server by name, and the outside (Telegram, WhatsApp,
    # the web) only through agent-proxy, which refuses private
    # addresses: not the home network, Tailscale or this machine. Runs
    # as your user, Low CPU priority. Its own gateway stays inside it.
    [[ -n "$(agent_kind)" ]] || return 0
    local uid gid z deps
    uid="$(id -u)"
    gid="$(id -g)"
    z="$(volume_label)"
    write_agent_env

    deps="      - $(server_service)
      - searxng
      - agent-proxy"
    mcp_needed && deps="$deps
      - mcp-searxng"

    agent_proxy_service_yaml

    if [[ "$(agent_kind)" == "hermes" ]]; then
        # Its init (s6) starts as root, maps its user to yours
        # (HERMES_UID/GID) and runs the gateway as that user.
        mkdir -p "$DATA_DIR/agent/workspace"
        cat <<YAML

  agent:
    image: $HERMES_IMAGE
    container_name: ai-agent
    networks:
      - agent
    cpu_shares: $CLIENT_CPU_SHARES
    depends_on:
$deps
    env_file: ./agent.env
    environment:
$(agent_proxy_env_yaml)
    command: ["gateway", "run"]
    volumes:
      - ./data/agent:/opt/data$z
    restart: unless-stopped
YAML
    elif [[ "$(agent_kind)" == "zeroclaw" ]]; then
        write_zeroclaw_config
        cat <<YAML

  agent:
    image: $ZEROCLAW_IMAGE
    container_name: ai-agent
    networks:
      - agent
    user: "$uid:$gid"
    cpu_shares: $CLIENT_CPU_SHARES
    depends_on:
$deps
    env_file: ./agent.env
    environment:
$(agent_proxy_env_yaml)
      - HOME=/zeroclaw-data
      - ZEROCLAW_DATA_DIR=/zeroclaw-data/data
      - ZEROCLAW_gateway__host=127.0.0.1
      - ZEROCLAW_gateway__port=$ZEROCLAW_PORT
      - ZEROCLAW_agents__main__model_provider=$(zeroclaw_slot).home
      - "ZEROCLAW_providers__models__$(zeroclaw_slot)__home__uri=$(zeroclaw_server_uri)"
      - "ZEROCLAW_providers__models__$(zeroclaw_slot)__home__model=$(agent_model)"
      - ZEROCLAW_web_search__searxng_instance_url=$AGENT_SEARXNG_URL
    volumes:
      - ./data/agent:/zeroclaw-data$z
    security_opt:
      - no-new-privileges:true
    restart: unless-stopped
YAML
    else
        write_openclaw_config
        cat <<YAML

  agent:
    image: $OPENCLAW_IMAGE
    container_name: ai-agent
    networks:
      - agent
    user: "$uid:$gid"
    init: true
    cpu_shares: $CLIENT_CPU_SHARES
    depends_on:
$deps
    env_file: ./agent.env
    environment:
$(agent_proxy_env_yaml)
      - HOME=/data
      - OPENCLAW_HOME=/data
      - OPENCLAW_STATE_DIR=/data/.openclaw
      - OPENCLAW_CONFIG_PATH=/data/.openclaw/openclaw.json
      - OPENCLAW_CONFIG_DIR=/data/.openclaw
      - OPENCLAW_WORKSPACE_DIR=/data/workspace
      - OPENCLAW_DISABLE_BONJOUR=1
    command: ["node", "dist/index.js", "gateway", "--bind", "loopback", "--port", "$OPENCLAW_PORT"]
    volumes:
      - ./data/agent:/data$z
    cap_drop:
      - NET_RAW
      - NET_ADMIN
    security_opt:
      - no-new-privileges:true
    restart: unless-stopped
YAML
    fi

    # The isolated network (last in the file): internal (no route out)
    # and without an address for this machine on it, so the agent can't
    # reach the host's own services through the network's gateway.
    cat <<YAML

networks:
  agent:
    internal: true
    driver_opts:
      com.docker.network.bridge.inhibit_ipv4: "true"
YAML
}

agent_apply() {
    # Rewrites the files and (re)creates what changed.
    write_interface_files "$(default_model)"
    compose up -d --remove-orphans >/dev/null 2>&1
    [[ "$(agent_kind)" == "hermes" ]] && hermes_configure
    return 0
}

hermes_cli() {
    # Hermes' own command inside its container, as its (your) user.
    docker exec -u hermes ai-agent hermes "$@"
}

hermes_configure() {

    # Hermes keeps its settings in /opt/data (config.yaml and .env): set
    # through its own command, so its format stays its own. Then restart.
    local i env="$DATA_DIR/agent/.env" base key
    for i in $(seq 1 30); do
        hermes_cli config get model.default >/dev/null 2>&1 && break
        sleep 2
    done

    base="$(agent_openai_url)"
    if [[ "$(server_kind)" == "ollama" ]]; then
        key="ollama"
    else
        key="$(server_api_key)"
    fi

    hermes_cli config set model.provider custom >/dev/null 2>&1
    hermes_cli config set model.base_url "$base" >/dev/null 2>&1
    # The key itself goes in its .env, not on a command line (visible in
    # the process list): the config refers to it.
    # shellcheck disable=SC2016
    hermes_cli config set model.api_key '${AI_SERVER_KEY}' >/dev/null 2>&1
    hermes_cli config set model.default "$(agent_model)" >/dev/null 2>&1
    hermes_cli config set model.context_length "$(agent_context)" >/dev/null 2>&1
    [[ "$(server_kind)" == "ollama" ]] &&
        hermes_cli config set model.ollama_num_ctx "$(agent_context)" >/dev/null 2>&1
    hermes_cli config set terminal.cwd /opt/data/workspace >/dev/null 2>&1
    hermes_cli config set mcp_servers.websearch.url "$AGENT_MCP_URL" >/dev/null 2>&1

    # Messaging (its .env, yours only).
    [[ -f "$env" ]] || { : > "$env"; }
    chmod 600 "$env"
    env_set "$env" AI_SERVER_KEY "$key"
    if [[ -n "$(get_setting TELEGRAM_TOKEN)" ]]; then
        env_set "$env" TELEGRAM_BOT_TOKEN "$(get_setting TELEGRAM_TOKEN)"
        env_set "$env" TELEGRAM_ALLOWED_USERS "$(get_setting TELEGRAM_USER_ID)"
    fi
    if [[ -n "$(get_setting WHATSAPP_NUMBER)" ]]; then
        env_set "$env" WHATSAPP_ENABLED true
        env_set "$env" WHATSAPP_ALLOWED_USERS "$(get_setting WHATSAPP_NUMBER)"
        env_set "$env" WHATSAPP_MODE "$( [[ "$(get_setting WHATSAPP_OWN)" == "1" ]] && echo self-chat || echo bot)"
    fi

    docker restart ai-agent >/dev/null 2>&1
}

install_agent() {

    is_installed || { error "Not installed. Run Setup > Install."; return 1; }
    check_docker || return 1

    if [[ -n "$(agent_kind)" ]]; then
        info "$(agent_label) is installed."
        confirm "Remove it?" && remove_agent
        return 0
    fi

    local choice p
    echo "Which agent? You'll chat with it on Telegram or WhatsApp."
    echo
    echo "  1  ZeroClaw   light (Rust), works with every server; Telegram (recommended)"
    echo "  2  OpenClaw   very complete; heavier, best with Ollama; Telegram, WhatsApp"
    echo "  3  Hermes     learns skills and remembers; needs a 64K context (slow on"
    echo "                CPU, much more RAM); Telegram, WhatsApp"
    echo
    echo "  0  Back"
    echo
    read -r -p "Select [1]: " choice || return 1
    case "${choice:-1}" in
        1) choice=zeroclaw ;;
        2) choice=openclaw ;;
        3) choice=hermes ;;
        0) return 0 ;;
        *) error "Invalid selection."; return 1 ;;
    esac

    if [[ "$choice" == "hermes" ]]; then
        warning "Hermes needs a context of 64K tokens with local models: the model"
        warning "takes several GB more of RAM and each answer can take minutes on CPU."
        confirm "Install it anyway?" || return 0
    fi

    if [[ "$choice" == "openclaw" && "$(server_kind)" != "ollama" ]]; then
        warning "OpenClaw uses tools most reliably through Ollama's own API;"
        warning "with $(server_label) it goes through the OpenAI-compatible one."
        confirm "Install it anyway?" || return 0
    fi

    # SearXNG's and the MCP server's ports, unless they are ours, already
    # running for the chat's web search.
    local ours
    ours="$(docker ps --format '{{.Names}}' 2>/dev/null)"
    for p in "$SEARXNG_PORT:ai-searxng" "$MCP_SEARXNG_PORT:ai-mcp-searxng"; do
        [[ "$p" == *:* ]] && grep -qx "${p#*:}" <<< "$ours" && continue
        if port_in_use "${p%%:*}"; then
            error "Port ${p%%:*} is in use by another program: the agent needs it."
            return 1
        fi
    done

    save_setting AGENT "$choice"
    info "Installing $(agent_label) (downloads its image the first time)..."
    write_interface_files "$(default_model)"
    if ! compose pull agent agent-proxy searxng >/dev/null 2>&1 || ! compose up -d --remove-orphans >/dev/null 2>&1; then
        error "Could not start $(agent_label): check Agents > Agent logs."
        return 1
    fi
    [[ "$choice" == "hermes" ]] && { info "Configuring Hermes..."; hermes_configure; }

    success "$(agent_label) running with $(agent_model) (only on this machine)."
    echo
    echo "Best with models that use tools well: gpt-oss 20B or Qwen3.6 35B-A3B."
    if [[ "$choice" == "hermes" ]]; then
        info "Hermes asks the server for a 64K context: more RAM than the chat."
    elif (( $(context_length) < 16384 )); then
        warning "Agents need a longer context than the chat: set Models > Context size"
        warning "to 16K or more (it takes more RAM)."
    fi
    echo
    if confirm "Connect a Telegram bot now?"; then
        echo
        telegram_setup
    else
        info "Later: Agents > Telegram$( [[ "$choice" != "zeroclaw" ]] && echo " or WhatsApp")."
    fi
}

remove_agent() {

    local label
    label="$(agent_label)"
    save_setting AGENT ""
    agent_apply
    docker rmi "$ZEROCLAW_IMAGE" "$OPENCLAW_IMAGE" "$HERMES_IMAGE" "$AGENT_PROXY_IMAGE" >/dev/null 2>&1
    rm -f "$APP_DIR/agent.env"
    success "$label removed."

    if [[ -d "$DATA_DIR/agent" ]] && confirm "Also delete its memory and files (ai/data/agent)?"; then
        rm -rf "$DATA_DIR/agent" && success "Deleted."
    fi
}

telegram_setup() {

    [[ -n "$(agent_kind)" ]] || { error "Install an agent first (Agents > Personal agent)."; return 1; }

    local token code
    echo "1. In Telegram, open @BotFather, send /newbot and follow the steps."
    echo "2. Paste the bot token it gives you (Enter keeps the current one)."
    echo
    read -r -s -p "Bot token: " token || return 1
    echo
    if [[ -n "$token" ]]; then
        if [[ ! "$token" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
            error "That doesn't look like a bot token (123456:ABC...)."
            return 1
        fi
        save_setting TELEGRAM_TOKEN "$token"
    elif [[ -z "$(get_setting TELEGRAM_TOKEN)" ]]; then
        error "No token."
        return 1
    fi

    if [[ "$(agent_kind)" == "hermes" ]]; then
        # Hermes answers only the user IDs it's given.
        local uid_tg
        echo "3. Your Telegram user ID: send any message to @userinfobot and it"
        echo "   replies with it (a number)."
        echo
        read -r -p "User ID [$(get_setting TELEGRAM_USER_ID)]: " uid_tg || return 1
        uid_tg="${uid_tg:-$(get_setting TELEGRAM_USER_ID)}"
        if [[ ! "$uid_tg" =~ ^[0-9]+$ ]]; then
            error "A Telegram user ID is a number."
            return 1
        fi
        save_setting TELEGRAM_USER_ID "$uid_tg"
        info "Restarting Hermes with the bot..."
        agent_apply
        success "Done: write to your bot in Telegram. Only your account can use it."
        return 0
    fi

    info "Restarting $(agent_label) with the bot..."
    agent_apply
    compose restart agent >/dev/null 2>&1
    sleep 8

    echo
    if [[ "$(agent_kind)" == "zeroclaw" ]]; then
        # Without known users it prints a one-time code to pair the first.
        code="$(docker logs ai-agent 2>&1 | grep -i -o -E '/bind[ ]+[A-Za-z0-9-]+' | tail -n1)"
        echo "3. Pair your account: send this to your bot in Telegram:"
        echo
        if [[ -n "$code" ]]; then
            echo -e "     ${BOLD}$code${RESET}"
        else
            echo "     /bind <code>   (the code is in Agents > Logs)"
        fi
        echo
        echo "Only the account that sends it can use the bot."
    else
        echo "3. Send any message to your bot in Telegram: it answers with a"
        echo "   pairing code. Type it here to allow your account."
        echo
        read -r -p "Pairing code (Enter to do it later): " code || return 1
        [[ -z "$code" ]] && { info "Later: Agents > Telegram, Enter to keep the token."; return 0; }
        if [[ ! "$code" =~ ^[A-Za-z0-9-]+$ ]]; then
            error "Invalid code."
            return 1
        fi
        if docker exec ai-agent node dist/index.js pairing approve telegram "$code" >/dev/null 2>&1; then
            success "Your Telegram account can use the bot."
        else
            error "Couldn't approve that code (codes expire after 1 hour): see Agents > Logs."
            return 1
        fi
    fi
}

whatsapp_setup() {

    [[ -n "$(agent_kind)" ]] || { error "Install an agent first (Agents > Personal agent)."; return 1; }
    if [[ "$(agent_kind)" == "zeroclaw" ]]; then
        error "ZeroClaw's image has no WhatsApp (it needs a special build): use"
        error "Telegram, or OpenClaw or Hermes for WhatsApp."
        return 1
    fi

    local num own
    warning "WhatsApp has no official way for personal bots: this links the bot as"
    warning "a WhatsApp Web device, which WhatsApp may restrict. Best on a separate"
    warning "number (a second SIM or eSIM), only to chat with yourself."
    echo
    confirm "Continue?" || return 0
    echo
    if confirm_yes "Does the bot have its own WhatsApp number (recommended)?"; then
        own=0
    else
        own=1
        info "Then you talk to it in your chat with yourself (\"Message yourself\")."
    fi
    echo
    echo "Your own phone number, the one that will talk to the bot, with the"
    echo "country code (e.g. +34600111222):"
    read -r -p "Number: " num || return 1
    num="${num// /}"
    if [[ ! "$num" =~ ^\+?[0-9]{8,15}$ ]]; then
        error "Invalid number."
        return 1
    fi
    [[ "$num" == +* ]] || num="+$num"
    [[ "$(agent_kind)" == "hermes" ]] && num="${num#+}"

    save_setting WHATSAPP_NUMBER "$num"
    save_setting WHATSAPP_OWN "$own"
    info "Applying..."
    agent_apply
    sleep 5

    echo
    echo "Now link it: a QR code appears below. On the bot's phone: WhatsApp >"
    echo "Settings > Linked devices > Link a device, and scan it."
    echo
    pause
    if [[ "$(agent_kind)" == "openclaw" ]]; then
        docker exec -it ai-agent node dist/index.js channels login --channel whatsapp
    else
        docker exec -it -u hermes ai-agent hermes whatsapp
        docker restart ai-agent >/dev/null 2>&1
    fi
    echo
    info "If it linked, send a message to the bot (only $num can use it)."
}

choose_agent_model() {

    [[ -n "$(agent_kind)" ]] || { error "Install an agent first (Agents > Personal agent)."; return 1; }

    local models=() m i choice
    while IFS= read -r m; do
        [[ -n "$m" ]] && ! model_makes_images "$m" && models+=("$m")
    done < <(installed_models)
    [[ "${#models[@]}" -gt 0 ]] || { error "No models installed: Models > Download."; return 1; }

    echo "Model for $(agent_label) (now: $(agent_model)). The same one as the"
    echo "chat keeps a single model in RAM."
    echo
    for i in "${!models[@]}"; do
        printf "  %2d  %s\n" "$((i + 1))" "${models[$i]}"
    done
    echo
    echo "   0  Back"
    echo
    read -r -p "Select: " choice || return 1
    [[ "$choice" == "0" || -z "$choice" ]] && return 0
    [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#models[@]} )) ||
        { error "Invalid selection."; return 1; }

    save_setting AGENT_MODEL "${models[$((choice - 1))]}"
    agent_apply
    success "$(agent_label) uses ${models[$((choice - 1))]}."
}

agent_status() {
    local tg="no Telegram/WhatsApp yet" ch=()
    [[ -n "$(get_setting TELEGRAM_TOKEN)" ]] && ch+=("Telegram")
    [[ -n "$(get_setting WHATSAPP_NUMBER)" && "$(agent_kind)" != "zeroclaw" ]] && ch+=("WhatsApp")
    [[ "${#ch[@]}" -gt 0 ]] && tg="$(IFS=+; echo "${ch[*]}")"
    if [[ -z "$(agent_kind)" ]]; then
        echo -e "Agent       ${DIM}○ none${RESET}"
    elif [[ "$(agent_state)" == "running" ]]; then
        echo -e "Agent       ${GREEN}● ONLINE${RESET}  $(agent_label)  ${DIM}$(agent_model), $tg${RESET}"
    else
        echo -e "Agent       ${RED}● OFFLINE${RESET}  $(agent_label)"
    fi
}

agent_logs() {
    [[ -n "$(agent_kind)" ]] || { error "No agent installed."; return 1; }
    docker logs --tail 60 ai-agent 2>&1 | strip_control
}

agents_status() {
    if [[ "$(client_kind)" == "builtin" ]]; then
        echo -e "Web search  ${DIM}○ needs LibreChat or Open WebUI${RESET}"
    elif ! websearch_enabled; then
        echo -e "Web search  ${DIM}○ off${RESET}"
    elif [[ "$(websearch_state)" == "running" ]]; then
        echo -e "Web search  ${GREEN}● ON${RESET}  private SearXNG"
    else
        echo -e "Web search  ${RED}● OFFLINE${RESET}  SearXNG isn't running"
    fi
}

agents_menu() {

    local choice

    while true; do

        header "Agents"

        agents_status
        agent_status
        echo
        echo -e "${DIM}Agents are AIs with tools: they decide when to search the web, read"
        echo -e "a page and answer with what they found. In the chat: LibreChat >"
        echo -e "Agents, Open WebUI > Web Search. Personal agent: on Telegram.${RESET}"

        echo
        echo "  1  Web search in the chat (on/off)"
        echo
        echo "  2  Personal agent (install/remove)"
        echo "  3  Telegram"
        echo "  4  WhatsApp"
        echo "  5  Agent model"
        echo "  6  Agent logs"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) header "Web search"; toggle_web_search; pause ;;
            2) header "Personal agent"; install_agent; pause ;;
            3) header "Telegram"; telegram_setup; pause ;;
            4) header "WhatsApp"; whatsapp_setup; pause ;;
            5) header "Agent model"; choose_agent_model; pause ;;
            6) header "Agent logs"; agent_logs; pause ;;
            0) return ;;
            *) invalid_selection ;;
        esac

    done
}

agents_usage() {
    echo "Usage: $(basename "$0") agents [websearch|agent|telegram|whatsapp|model|logs|status]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  websearch      private web search in the chat on/off (SearXNG)"
    echo "  agent          personal agent (ZeroClaw, OpenClaw or Hermes) install/remove"
    echo "  telegram       connect the agent's Telegram bot and your account"
    echo "  whatsapp       link the agent to WhatsApp (OpenClaw, Hermes)"
    echo "  model          the agent's model"
    echo "  logs           the agent's last log lines"
    echo "  status         web search and agent status"
}

agents_dispatch() {

    case "${1:-menu}" in
        menu)      agents_menu ;;
        websearch) toggle_web_search ;;
        agent)     install_agent ;;
        telegram)  telegram_setup ;;
        whatsapp)  whatsapp_setup ;;
        model)     choose_agent_model ;;
        logs)      agent_logs ;;
        status)    agents_status; agent_status ;;
        -h|--help|help) agents_usage ;;
        *)
            error "Unknown command: $1"
            echo
            agents_usage
            exit 1
            ;;
    esac
}

# ============================================================
# SECTION: setup
# ============================================================

choose_server() {

    local choice

    echo "Which server? (it runs the models)"
    echo
    echo "  1  Ollama      chat and code; easiest to download and manage models (default)"
    echo "  2  llama.cpp   chat and code; lightest, uses almost any graphics card"
    echo "  3  LocalAI     all in one: chat, code and creating pictures; heavier"
    echo "  4  KoboldCpp   chat, code and creating pictures; light, a single program"
    if ik_cpu_ok; then
        echo "  5  ik_llama.cpp  chat and code; fastest on CPU (no graphics card), built"
        echo "                 on this machine the first time (15-30 minutes)"
    else
        echo -e "  ${DIM}5  ik_llama.cpp  needs an x86-64 CPU with AVX2 (not this one)${RESET}"
    fi
    echo
    read -r -p "Select [1]: " choice || return 1

    case "${choice:-1}" in
        1) save_setting SERVER ollama ;;
        2) save_setting SERVER llamacpp ;;
        3) save_setting SERVER localai ;;
        4) save_setting SERVER koboldcpp ;;
        5)
            ik_cpu_ok || { error "ik_llama.cpp needs an x86-64 CPU with AVX2."; return 1; }
            save_setting SERVER ikllama
            ;;
        *) error "Invalid selection."; return 1 ;;
    esac
}

choose_client() {

    local choice n=2

    echo "Which web page do you chat in?"
    echo
    echo "  1  LibreChat    full chat app with accounts (default)"
    echo "  2  Open WebUI   lighter chat app with accounts"
    if server_has_web; then
        n=3
        if [[ "$(server_kind)" == "localai" ]]; then
            echo "  3  LocalAI's own web page   chat, pictures and model gallery, with accounts"
        elif [[ "$(server_kind)" == "koboldcpp" ]]; then
            echo "  3  KoboldCpp's own web page   chat, stories and pictures, protected by an API key"
        else
            echo "  3  llama.cpp's own web page   simple chat, protected by an API key"
        fi
    fi
    echo
    read -r -p "Select [1]: " choice || return 1

    case "${choice:-1}" in
        1) save_setting CLIENT librechat; save_setting UI_PORT "$LC_PORT_DEFAULT" ;;
        2) save_setting CLIENT openwebui; save_setting UI_PORT "$OWUI_PORT_DEFAULT" ;;
        3)
            if [[ "$n" -eq 3 ]]; then
                save_setting CLIENT builtin
                save_setting UI_PORT "$(server_port)"
            else
                error "Invalid selection."
                return 1
            fi
            ;;
        *) error "Invalid selection."; return 1 ;;
    esac
}

choose_gpu() {

    server_gpu_capable || return 0

    echo "This machine has a graphics card $(server_label) can use: $(gpu_label)."
    gpu_intro
    echo "You can change it later in Models > GPU."
    echo
    if confirm "Use the $(gpu_label) graphics?" && ensure_gpu_ready; then
        save_setting GPU 1
    else
        save_setting GPU 0
    fi
}

install_server() {

    header "Install"

    if is_installed; then
        warning "Already installed ($(server_label) + $(ui_label)). To switch, Uninstall first."
        pause
        return 0
    fi

    case "$(distro_family)" in
        debian|fedora|arch) ;;
        *) warning "Untested distribution: Debian, Fedora, Arch and derivatives are supported." ;;
    esac

    echo "This installs, all in Docker:"
    echo "  - a server that runs the models (independent of any other AI service)"
    echo "  - a web page to chat in, and a first model"
    echo "  - optional access from your home network and through Tailscale"
    echo

    # 1. Server, client, GPU
    choose_server || { rm -f "$SETTINGS_FILE"; pause; return 1; }
    pick_server_port || { rm -f "$SETTINGS_FILE"; pause; return 1; }
    echo
    choose_client || { rm -f "$SETTINGS_FILE"; pause; return 1; }
    echo
    choose_gpu

    local port
    local -a ports=("$(server_port)")
    [[ "$(client_kind)" != "builtin" ]] && ports+=("$(ui_port)")
    [[ "$(ui_kind)" == "librechat" ]] && ports+=("$LC_MONGO_PORT" "$LC_MEILI_PORT")
    for port in "${ports[@]}"; do
        if port_in_use "$port"; then
            error "Port $port is already in use by another program."
            rm -f "$SETTINGS_FILE"
            pause
            return 1
        fi
    done

    # 2. Dependencies + Docker
    echo
    install_dependencies
    case $? in
        0) ;;
        2)
            warning "Log out and back in (or reboot) so the docker group applies,"
            warning "then run Setup > Install again."
            pause
            return 1
            ;;
        *) pause; return 1 ;;
    esac

    # 3. First model (chosen now, downloaded once the server is up)
    echo
    local model
    while true; do
        if model="$(pick_model "Choose the first model")"; then
            check_model_fits "$model" && break
            continue
        fi
        model=""
        echo
        if confirm "Continue the install without a model (add one later from Models > Download)?"; then
            break
        fi
        info "Install cancelled -- nothing was set up."
        rm -f "$SETTINGS_FILE"
        pause
        return 1
    done
    [[ -n "$model" ]] && save_setting DEFAULT_MODEL "$model"

    # 4. Containers
    echo
    info "Setting up $(server_label) and $(ui_label)..."
    write_interface_files "$(default_model)"

    if [[ "$(server_kind)" == "ikllama" ]] && ! docker image inspect "$IKLLAMA_IMAGE" >/dev/null 2>&1; then
        ik_build_image || { pause; return 1; }
    fi

    info "Downloading the images (the first time takes a few minutes)..."
    if ! compose pull; then
        error "Could not download the images."
        pause
        return 1
    fi

    ensure_server_running || { pause; return 1; }
    success "$(server_label) running (CPU priority: $(cpu_priority_label)$(gpu_enabled && echo ", $(gpu_label) GPU on"))."

    # 5. Model
    if [[ -n "$model" ]]; then
        echo
        info "Downloading $model..."
        if server_pull_model "$model"; then
            success "$model ready."
        else
            warning "Model not downloaded: add one later from Models > Download."
            # The first one downloaded later becomes the default.
            save_setting DEFAULT_MODEL ""
        fi
    fi

    # 6. Interface
    echo
    if ! compose up -d; then
        error "Could not start $(ui_label)."
        pause
        return 1
    fi

    info "Waiting for $(ui_label) to answer..."
    if wait_for_ui; then
        success "$(ui_label) is running at $(local_url)."
    else
        warning "$(ui_label) isn't answering yet: check Server > Logs."
    fi

    if librechat_secure_mongo; then
        write_interface_files "$(default_model)"
        compose up -d >/dev/null 2>&1 && wait_for_ui >/dev/null
    fi

    # 7. Remote access
    echo
    if confirm_yes "Enable access from other devices (home network and Tailscale)?"; then
        enable_remote || warning "Enable it later from Network."
    fi

    echo
    success "Done."
    echo
    if remote_enabled && remote_url >/dev/null 2>&1; then
        info "Open $(remote_show_url) on your phone (with Tailscale connected)."
        if lan_enabled && lan_url >/dev/null; then
            info "At home, also $(lan_url)."
        fi
        if [[ "$(serve_proto)" == "https" ]]; then
            info "In the browser menu, \"Add to Home screen\" installs it as an app."
        else
            info "In the browser menu, \"Add to Home screen\" adds a shortcut to it."
        fi
    else
        info "Open $(local_url) on this machine."
    fi
    case "$(client_kind)" in
        librechat)
            info "The first account you create is the administrator. Then close sign-ups"
            info "in Network > Sign-ups, so nobody else can create one."
            ;;
        openwebui)
            info "The first account you create is the administrator; later sign-ups wait"
            info "for its approval."
            ;;
        builtin)
            if [[ "$(server_kind)" == "localai" ]]; then
                info "The first account you create is the administrator; later sign-ups wait"
                info "for its approval."
            else
                info "The page asks for this API key (also in Server > Status):"
                echo "    $(server_api_key)"
            fi
            ;;
    esac

    pause
}

update_server() {

    header "Update"

    # The main menu's background check uses git too: let it finish.
    update_check_wait

    # First the script itself: if it updates, it re-opens and comes
    # back here (AM_SELF_UPDATED set) to carry on.
    if [[ -n "${AM_SELF_UPDATED:-}" ]]; then
        unset AM_SELF_UPDATED
        success "Script updated."
    else
        self_update_run
    fi
    echo

    is_installed || { error "Not installed yet."; pause; return 1; }
    check_docker || { pause; return 1; }

    librechat_secure_mongo || true

    info "Updating $(server_label) and $(ui_label)..."
    write_interface_files "$(default_model)"

    if [[ "$(server_kind)" == "ikllama" ]]; then
        if ik_cpu_changed; then
            warning "ik_llama.cpp was built for another CPU: it must be rebuilt here."
            confirm_yes "Rebuild it now (15-30 minutes)?" && { ik_build_image || true; }
        elif confirm "Also rebuild ik_llama.cpp with its latest code (15-30 minutes)?"; then
            ik_build_image || true
        fi
    fi

    if compose pull && compose up -d; then
        wait_for_server && wait_for_ui &&
            success "Updated: $(server_label) $(server_version), $(ui_label)."
        docker image prune -f >/dev/null 2>&1
    else
        error "Could not update."
    fi

    remote_sync

    pause
}

uninstall_server() {

    header "Uninstall"

    if ! is_installed && [[ ! -d "$APP_DIR" ]]; then
        info "Nothing to uninstall."
        pause
        return 0
    fi

    local label answer
    label="$(ui_label)"

    echo "This removes completely:"
    echo "  - $(server_label), $label, their containers and images"
    echo "  - all models, chats, accounts and settings ($APP_DIR)"
    echo "  - the Tailscale remote access entry"
    echo
    echo "Any other AI service on this machine is not touched."
    echo

    read -r -p "Type DELETE to confirm: " answer
    [[ "$answer" == "DELETE" ]] || { info "Cancelled."; pause; return 0; }

    echo

    # Tailscale serve entry
    if remote_enabled; then
        disable_remote --keep-down >/dev/null 2>&1 || warning "Check: sudo tailscale serve status"
    fi

    # Containers, data and images. Open WebUI runs as root, so its files
    # are deleted from inside a container (no sudo needed).
    if check_docker >/dev/null 2>&1 && [[ -f "$COMPOSE_FILE" ]]; then

        compose down --remove-orphans >/dev/null 2>&1

        if [[ "$(ui_kind)" == "openwebui" && -d "$DATA_DIR/open-webui" ]]; then
            docker run --rm -v "$DATA_DIR:/d$(volume_label)" --entrypoint sh "$OWUI_IMAGE" \
                -c 'rm -rf /d/open-webui' >/dev/null 2>&1
        fi

        compose down --rmi all --volumes >/dev/null 2>&1
        success "Containers and images removed."
    fi

    if ! rm -rf "$APP_DIR" 2>/dev/null; then
        ensure_sudo_cached "Deleting files owned by root in $APP_DIR" &&
            sudo rm -rf "$APP_DIR"
    fi
    [[ -d "$APP_DIR" ]] && error "Could not delete $APP_DIR." || success "Models and data removed."

    echo
    success "Uninstalled. Docker and Tailscale stay installed (other services use them)."

    pause
}

setup_menu() {

    local choice rc just_updated=0 had_updates

    # Re-opened after the script updated itself from Setup > Update:
    # carry on with the update.
    if [[ -n "${AM_SELF_UPDATED:-}" ]]; then
        update_server
        update_check_refresh
        [[ -z "$UPDATE_SUMMARY" ]] && just_updated=1
    fi

    # Opened straight from the command line: start the check here.
    [[ -z "$UPDATE_CHECK_STATE" ]] && update_check_start

    while true; do

        update_check_poll

        header "Setup"

        if is_installed; then
            echo -e "Status   ${GREEN}● installed${RESET} ($(ui_label))"
        else
            echo -e "Status   ${DIM}○ not installed${RESET}"
        fi

        update_status_line "Updates  " "$just_updated"

        echo
        echo "  1  Update"
        echo
        echo "  2  Install"
        echo "  3  Uninstall"
        echo
        echo "  0  Back"
        echo

        menu_read
        rc=$?
        [[ "$rc" -eq 1 ]] && exit 0
        [[ "$rc" -eq 2 ]] && continue
        choice="$MENU_CHOICE"

        just_updated=0
        had_updates="$UPDATE_SUMMARY"

        case "$choice" in
            1)
                update_server
                update_check_refresh
                [[ -n "$had_updates" && -z "$UPDATE_SUMMARY" ]] && just_updated=1
                ;;
            2)
                install_server
                update_check_refresh
                ;;
            3)
                uninstall_server
                update_check_refresh
                ;;
            0) return ;;
            *) invalid_selection ;;
        esac

    done
}

setup_usage() {
    echo "Usage: $(basename "$0") setup [install|update|uninstall]"
    echo
    echo "  (no argument)   interactive menu"
    echo "  install         Docker, a server, a web page, a model and home/Tailscale access"
    echo "  update          the script itself, then the latest server and web page images"
    echo "  uninstall       remove everything"
}

setup_dispatch() {

    case "${1:-menu}" in
        menu)      setup_menu ;;
        install)   install_server ;;
        update)    update_server ;;
        uninstall) uninstall_server ;;
        -h|--help|help) setup_usage ;;
        *)
            error "Unknown setup command: $1"
            echo
            setup_usage
            exit 1
            ;;
    esac
}

# ============================================================
# Script self-update
#
# The script updates itself from its GitHub repository (branch
# main), only when asked: first step of Setup > Update. Runs without
# a keyboard never check or update.
#
# - If the script's folder is a git clone of the repository (the
#   README's install), it's updated with git (fast-forward only;
#   refused on local changes).
# - Otherwise the repository is kept in a small hidden cache
#   ($SELF_UPDATE_CACHE). The new version is written to a temp file
#   next to the script, checked (complete, bash -n), the old one is
#   kept as .bak, and the new one swapped in with a single mv -- a
#   running copy keeps reading the old file.
# - Then the script re-opens itself and carries on with the update.
# - No connection to GitHub: it says so and carries on.
#
# Every time the main menu opens (or Setup, opened from the command
# line), a background job fetches the repository (git fetch only,
# nothing is changed). The main and Setup menus show "Updates ●
# checking..." and redraw themselves once when it's done: "Updates ●
# script" when there's a new version; without a connection the line
# just goes away.
# ============================================================

SELF_UPDATE_REPO="https://github.com/miqcasrag/ai-manager.git"
SELF_UPDATE_BRANCH="main"
SELF_UPDATE_FILE="ai-manager.sh"      # its name in the repository
SELF_UPDATE_CACHE="$SCRIPT_DIR/.ai-update.git"
SELF_UPDATE_TIMEOUT=60

SELF_UPDATE_COMMITS=()
SELF_UPDATE_KNOWN=1

UPDATE_CHECK_STATE=""     # "" (not started) / checking / done
UPDATE_CHECK_PID=""
UPDATE_CHECK_DIR=""
UPDATE_SUMMARY=""         # "script" when a new version is available

strip_control() {
    # Text from outside (commit messages) without control characters,
    # so it can't send escape codes to the terminal. Keeps tabs and
    # new lines.
    tr -d '\000-\010\013-\037\177'
}

update_git() {
    # $1 = timeout in seconds, then git's arguments, for anything that
    # goes to GitHub. Never prompts (a missing/private repository fails
    # instead of asking for a password) and never waits longer than
    # the timeout.
    local secs="$1"
    shift
    GIT_TERMINAL_PROMPT=0 timeout "$secs" git "$@" < /dev/null
}

update_pager() {
    # Shows stdin with less (q goes back), or just prints it.
    if [[ -t 1 ]] && command -v less > /dev/null 2>&1; then
        { cat; echo "(q to go back)"; } | less -R
    else
        cat
    fi
}

update_ask() {
    # $1 = what ("Update $1?"), then optionally a command that prints
    # every change: then "l" shows them (and asks again).
    # Returns 0 = yes (Enter too), 1 = no, 2 = no answer (input ended).
    local what="$1" answer prompt
    shift

    if [[ "$#" -gt 0 ]]; then
        prompt="Update $what? [Y/n, l = list all changes] "
    else
        prompt="Update $what? [Y/n] "
    fi

    while true; do
        read -r -p "$prompt" answer || return 2
        if [[ "$#" -gt 0 && "$answer" =~ ^[Ll]$ ]]; then
            "$@" | update_pager
            continue
        fi
        [[ -z "$answer" || "$answer" =~ ^[Yy] ]] && return 0
        return 1
    done
}

self_update_is_clone() {
    # The script's own folder is a git clone of the repository.
    local dir url
    dir="$(dirname -- "$SCRIPT_PATH")"
    [[ -d "$dir/.git" ]] || return 1
    url="$(git -C "$dir" remote get-url origin 2>/dev/null)" || return 1
    [[ "$url" == *miqcasrag/ai-manager* ]] || return 1
    git -C "$dir" ls-files --error-unmatch -- "$(basename -- "$SCRIPT_PATH")" > /dev/null 2>&1
}

self_update_gitdir() {
    # Prints the git option that points at the repository to read:
    # the script's own clone, or the hidden cache.
    if self_update_is_clone; then
        printf '%s\n' "--git-dir=$(dirname -- "$SCRIPT_PATH")/.git"
    else
        printf '%s\n' "--git-dir=$SELF_UPDATE_CACHE"
    fi
}

self_update_fetch() {
    # $1 = timeout in seconds. Brings the latest version from GitHub
    # into origin/main. Returns 1 when it can't be reached.
    local secs="$1" gitdir

    command -v git > /dev/null 2>&1 || return 1

    if ! self_update_is_clone && [[ ! -d "$SELF_UPDATE_CACHE" ]]; then
        git init --quiet --bare "$SELF_UPDATE_CACHE" > /dev/null 2>&1 || return 1
    fi

    gitdir="$(self_update_gitdir)"

    update_git "$secs" "$gitdir" fetch --quiet "$SELF_UPDATE_REPO" \
        "+refs/heads/$SELF_UPDATE_BRANCH:refs/remotes/origin/$SELF_UPDATE_BRANCH"
}

self_update_status() {
    # Compares this copy with origin/main (no network). Fills
    # SELF_UPDATE_COMMITS with the new changes ("abc1234  2026-12-16
    # message") and SELF_UPDATE_KNOWN (0 = this copy doesn't match
    # any published version, e.g. edited by hand).
    # Returns 0 = update available, 1 = up to date, 2 = can't tell.
    local gitdir ref="origin/$SELF_UPDATE_BRANCH" local_blob remote_blob
    local line commit="" base=""

    SELF_UPDATE_COMMITS=()
    SELF_UPDATE_KNOWN=1

    command -v git > /dev/null 2>&1 || return 2

    gitdir="$(self_update_gitdir)"

    git "$gitdir" rev-parse --verify --quiet "$ref" > /dev/null 2>&1 || return 2

    if self_update_is_clone; then

        mapfile -t SELF_UPDATE_COMMITS < <(
            git "$gitdir" log --format='%h  %ad  %s' --date=short "HEAD..$ref" 2>/dev/null | strip_control
        )

        [[ "${#SELF_UPDATE_COMMITS[@]}" -gt 0 ]] && return 0
        return 1
    fi

    remote_blob="$(git "$gitdir" rev-parse --verify --quiet "$ref:$SELF_UPDATE_FILE" 2>/dev/null)" || return 2
    local_blob="$(git hash-object --no-filters -- "$SCRIPT_PATH" 2>/dev/null)" || return 2

    [[ "$local_blob" == "$remote_blob" ]] && return 1

    # Which published version is this copy? Walk the file's history
    # (newest first) for the commit whose version matches it.
    while IFS= read -r line; do
        if [[ "$line" == C\ * ]]; then
            commit="${line#C }"
        elif [[ "$line" == :* ]]; then
            line="${line%%$'\t'*}"
            read -r _ _ _ line _ <<< "$line"
            if [[ "$line" == "$local_blob" ]]; then
                base="$commit"
                break
            fi
        fi
    done < <(git "$gitdir" log --format='C %H' --raw --no-abbrev "$ref" -- "$SELF_UPDATE_FILE" 2>/dev/null)

    if [[ -n "$base" ]]; then
        mapfile -t SELF_UPDATE_COMMITS < <(
            git "$gitdir" log --format='%h  %ad  %s' --date=short "$base..$ref" -- "$SELF_UPDATE_FILE" 2>/dev/null | strip_control
        )
    else
        SELF_UPDATE_KNOWN=0
        mapfile -t SELF_UPDATE_COMMITS < <(
            git "$gitdir" log -n 5 --format='%h  %ad  %s' --date=short "$ref" -- "$SELF_UPDATE_FILE" 2>/dev/null | strip_control
        )
    fi

    return 0
}

self_update_check_file() {
    # $1 = downloaded script: not empty, starts with the shebang, ends
    # with the final "esac" (so it isn't cut short), no syntax errors.
    local f="$1"
    [[ -s "$f" ]] || return 1
    [[ "$(head -n 1 "$f")" == "#!/usr/bin/env bash" ]] || return 1
    [[ "$(grep -v '^[[:space:]]*$' "$f" | tail -n 1)" == "esac" ]] || return 1
    bash -n "$f" 2> /dev/null
}

self_update_apply() {
    # Puts origin/main in place. Returns 1 (nothing changed) on any
    # problem.
    local dir name gitdir tmp new
    dir="$(dirname -- "$SCRIPT_PATH")"
    name="$(basename -- "$SCRIPT_PATH")"
    gitdir="$(self_update_gitdir)"

    if self_update_is_clone; then

        # core.fileMode=false: "chmod +x" after cloning isn't a local
        # change; the executable bit is put back after the update.
        if [[ -n "$(git -C "$dir" -c core.fileMode=false status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
            warning "The script's folder has local changes:"
            echo
            git -C "$dir" -c core.fileMode=false status --short --untracked-files=no
            echo
            error "Script update cancelled to avoid overwriting them."
            return 1
        fi

        if [[ "$(git -C "$dir" symbolic-ref --short HEAD 2>/dev/null)" != "$SELF_UPDATE_BRANCH" ]]; then
            error "The script's folder isn't on the $SELF_UPDATE_BRANCH branch -- script update cancelled."
            return 1
        fi

        tmp="$(mktemp)" || return 1
        if ! git "$gitdir" show "origin/$SELF_UPDATE_BRANCH:$name" > "$tmp" 2>/dev/null ||
           ! self_update_check_file "$tmp"; then
            rm -f "$tmp"
            error "The new version didn't pass the checks -- script not changed."
            return 1
        fi
        rm -f "$tmp"

        local was_exec=0
        [[ -x "$SCRIPT_PATH" ]] && was_exec=1

        if ! git -C "$dir" -c core.fileMode=false merge --ff-only --quiet "origin/$SELF_UPDATE_BRANCH"; then
            error "git couldn't update the script (your copy has its own commits?) -- script not changed."
            return 1
        fi

        [[ "$was_exec" -eq 1 ]] && chmod +x "$SCRIPT_PATH" 2> /dev/null

        return 0
    fi

    new="$dir/.$name.new"

    if ! git "$gitdir" show "origin/$SELF_UPDATE_BRANCH:$SELF_UPDATE_FILE" > "$new" 2>/dev/null ||
       ! self_update_check_file "$new"; then
        rm -f "$new"
        error "The new version didn't pass the checks -- script not changed."
        return 1
    fi

    chmod --reference="$SCRIPT_PATH" "$new" 2> /dev/null || chmod 755 "$new"

    if ! cp -p -- "$SCRIPT_PATH" "$SCRIPT_PATH.bak"; then
        rm -f "$new"
        error "Couldn't save the current version as $name.bak -- script not changed."
        return 1
    fi

    if ! mv -f -- "$new" "$SCRIPT_PATH"; then
        rm -f "$new"
        error "Couldn't replace the script -- script not changed."
        return 1
    fi

    info "Previous version kept as $name.bak"
    return 0
}

self_update_list_all() {
    # "l" at the script's question: every new change.
    local line n="${#SELF_UPDATE_COMMITS[@]}"

    if [[ "$SELF_UPDATE_KNOWN" -eq 0 ]]; then
        echo -e "${BOLD}Script -- latest changes${RESET}"
    elif [[ "$n" -eq 1 ]]; then
        echo -e "${BOLD}Script -- 1 new change${RESET}"
    else
        echo -e "${BOLD}Script -- all $n new changes${RESET}"
    fi
    echo "────────────────────────────────────────"

    for line in "${SELF_UPDATE_COMMITS[@]}"; do
        echo "$line"
    done
    echo
}

self_update_run() {
    # Interactive, first step of Setup > Update (or the CLI). Returns
    # when there's nothing to do or it was skipped; on success it
    # re-opens the script, which carries on with the update in the new
    # version (see top_menu, setup_menu, update_server).
    local i shown=15 rc=0

    # Only with someone at the keyboard to answer.
    [[ -t 0 ]] || return 1

    if ! command -v git > /dev/null 2>&1; then
        warning "git is not installed -- can't check for script updates."
        return 1
    fi

    info "Checking for script updates..."

    if ! self_update_fetch "$SELF_UPDATE_TIMEOUT" > /dev/null 2>&1; then
        warning "Couldn't check for script updates (no connection to GitHub)."
        return 1
    fi

    self_update_status || rc=$?

    case "$rc" in
        1)
            success "The script is up to date."
            return 0
            ;;
        2)
            warning "Couldn't read the script's latest version."
            return 1
            ;;
    esac

    echo
    info "A new version of the script is available:"
    echo
    for ((i = 0; i < ${#SELF_UPDATE_COMMITS[@]} && i < shown; i++)); do
        echo "    ${SELF_UPDATE_COMMITS[i]}"
    done
    if [[ "${#SELF_UPDATE_COMMITS[@]}" -gt "$shown" ]]; then
        echo "    ... and $(( ${#SELF_UPDATE_COMMITS[@]} - shown )) more"
    fi
    echo

    if [[ "$SELF_UPDATE_KNOWN" -eq 0 ]]; then
        warning "Your copy doesn't match any published version (edited by hand?) -- the latest changes are listed."
        info "It will be kept as $(basename -- "$SCRIPT_PATH").bak."
        echo
    fi

    if ! update_ask "the script now" self_update_list_all; then
        info "Script update skipped."
        return 1
    fi

    echo
    self_update_apply || return 1

    success "Script updated -- re-opening it..."
    sleep 2

    update_check_cleanup     # exec doesn't run the EXIT trap

    # Through bash, so it works even without the executable bit.
    exec env AM_SELF_UPDATED=1 "${BASH:-bash}" "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
}

# ------------------------------------------------------------
# Background check (main menu)
# ------------------------------------------------------------

update_check_collect() {
    # $1 = fetch (go to GitHub first) or local (what's already
    # fetched). Prints "script" when a new version is available.
    local rc=0

    if [[ "$1" == "fetch" ]]; then
        self_update_fetch "$SELF_UPDATE_TIMEOUT" > /dev/null 2>&1 || return 0
    fi

    self_update_status > /dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 0 ]] && echo "script"
    return 0
}

update_check_start() {
    # Main or Setup menu, interactive only: start the background check.
    [[ -t 0 && -t 1 ]] || return 0
    command -v git > /dev/null 2>&1 || return 0

    UPDATE_CHECK_DIR="$(mktemp -d 2> /dev/null)" || return 0
    trap 'update_check_cleanup' EXIT

    (
        update_check_collect fetch > "$UPDATE_CHECK_DIR/result.tmp" 2> /dev/null
        mv -f "$UPDATE_CHECK_DIR/result.tmp" "$UPDATE_CHECK_DIR/result" 2> /dev/null
    ) < /dev/null > /dev/null 2>&1 &

    UPDATE_CHECK_PID="$!"
    UPDATE_CHECK_STATE="checking"
}

update_check_cleanup() {
    # Leaving (or re-opening the script): drop the check's temp folder.
    [[ -n "$UPDATE_CHECK_DIR" ]] && rm -rf "$UPDATE_CHECK_DIR"
    UPDATE_CHECK_DIR=""
}

update_check_poll() {
    # True (once) when the background check has just finished: its
    # result is now in UPDATE_SUMMARY.
    [[ "$UPDATE_CHECK_STATE" == "checking" ]] || return 1

    if [[ -f "$UPDATE_CHECK_DIR/result" ]]; then
        UPDATE_SUMMARY="$(cat "$UPDATE_CHECK_DIR/result" 2> /dev/null)"
    elif kill -0 "$UPDATE_CHECK_PID" 2> /dev/null; then
        return 1
    else
        UPDATE_SUMMARY=""      # ended without a result
    fi

    update_check_cleanup
    UPDATE_CHECK_STATE="done"
    return 0
}

update_check_wait() {
    # Before the update itself (it uses git on the same repository):
    # let the background check end.
    [[ "$UPDATE_CHECK_STATE" == "checking" ]] || return 0
    kill -0 "$UPDATE_CHECK_PID" 2> /dev/null || return 0

    info "Waiting for the update check to finish..."
    while kill -0 "$UPDATE_CHECK_PID" 2> /dev/null; do
        sleep 0.2
    done
}

menu_read() {
    # Reads the menu choice into MENU_CHOICE. While the update check
    # runs, waits in 1-second steps and returns 2 when it has just
    # finished (redraw; anything typed is kept). 1 = input ended.
    local rc

    MENU_CHOICE=""

    if [[ "$UPDATE_CHECK_STATE" == "checking" ]]; then
        printf 'Select: '
        while true; do
            read -r -t 1 MENU_CHOICE
            rc=$?
            [[ "$rc" -eq 0 ]] && return 0
            [[ "$rc" -gt 128 ]] || return 1
            update_check_poll && return 2
        done
    fi

    read -r -p "Select: " MENU_CHOICE || return 1
}

update_status_line() {
    # The "Updates" line of the main and Setup menus. $1 = label
    # padded to the menu's width, $2 = 1 to say "all up to date".
    if [[ "$UPDATE_CHECK_STATE" == "checking" ]]; then
        echo -e "$1${DIM}● checking...${RESET}"
    elif [[ -n "$UPDATE_SUMMARY" ]]; then
        echo -e "$1${YELLOW}● $UPDATE_SUMMARY${RESET}"
    elif [[ "${2:-0}" -eq 1 ]]; then
        echo -e "$1${GREEN}● all up to date${RESET}"
    fi
    return 0
}

update_check_refresh() {
    # Back in the main menu after something that may have updated:
    # work the line out again from what's already fetched (no
    # network). A check still running brings its own result.
    command -v git > /dev/null 2>&1 || return 0

    if [[ "$UPDATE_CHECK_STATE" == "checking" ]]; then
        kill -0 "$UPDATE_CHECK_PID" 2> /dev/null && return 0
        update_check_cleanup
    fi

    UPDATE_CHECK_STATE="done"
    UPDATE_SUMMARY="$(update_check_collect local)"
}

# ============================================================
# Top-level menu and CLI entry point
# ============================================================

top_menu() {

    local choice rc

    # Re-opened after the script updated itself during Setup > Update:
    # carry on there. Otherwise start the background update check.
    if [[ -n "${AM_SELF_UPDATED:-}" ]]; then
        setup_menu
        update_check_refresh
    else
        update_check_start
    fi

    while true; do

        update_check_poll

        header "AI Manager"

        print_status_lines

        update_status_line "Updates     "

        echo
        echo "  1  Server"
        echo "  2  Models"
        echo "  3  Network"
        echo "  4  Agents"
        echo
        echo "  5  Setup"
        echo
        echo "  0  Exit"
        echo

        menu_read
        rc=$?
        [[ "$rc" -eq 1 ]] && exit 0
        [[ "$rc" -eq 2 ]] && continue
        choice="$MENU_CHOICE"

        case "$choice" in
            1) server_menu ;;
            2) models_menu ;;
            3) network_menu ;;
            4) agents_menu ;;
            5)
                setup_menu
                update_check_refresh
                ;;
            0)
                clear_screen
                exit 0
                ;;
            *) invalid_selection ;;
        esac

    done
}

top_usage() {
    echo "Usage: $(basename "$0") [server|models|network|agents|setup] [args...]"
    echo
    echo "  (no argument)  interactive top-level menu"
    echo
    echo "  server  [args...]   start/stop/restart, status, logs"
    echo "  models  [args...]   download, remove, test models; memory, CPU, GPU"
    echo "  network [args...]   home network and Tailscale access, sign-ups"
    echo "  agents  [args...]   web search and a personal agent (Telegram, WhatsApp)"
    echo "  setup   [args...]   install, update, uninstall"
    echo
    echo "Run '$(basename "$0") <section> --help' for that section's own commands."
}

model_list_load

if [[ "$EUID" -eq 0 ]]; then
    error "Run this script as your normal user (it asks for sudo when needed)."
    exit 1
fi

case "${1:-}" in
    "")        top_menu ;;
    server)    shift; server_dispatch "$@" ;;
    models)    shift; models_dispatch "$@" ;;
    network)   shift; network_dispatch "$@" ;;
    agents)    shift; agents_dispatch "$@" ;;
    setup)     shift; setup_dispatch "$@" ;;
    -h|--help|help) top_usage ;;
    *)
        error "Unknown section: $1"
        echo
        top_usage
        exit 1
        ;;
esac
