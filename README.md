# AI Manager

A single Bash script to run **local AI** on your own machine with Docker:
a **server** that runs the models and a **client** (the web page you chat
in), reachable from your home network and through **Tailscale**.

| Servers | |
|---|---|
| **Ollama** | Chat and code; easiest to download and manage models |
| **llama.cpp** | Chat and code; lightest, uses almost any graphics card |
| **LocalAI** | All in one: chat, code and creating pictures |
| **KoboldCpp** | Chat, code and creating pictures; light, a single program |
| **ik_llama.cpp** | Chat and code; fastest on CPU (no graphics card), built on this machine |

| Clients | |
|---|---|
| **LibreChat** | Full chat app with accounts (default) |
| **Open WebUI** | Lighter chat app with accounts |
| **Built-in** | The server's own web page (llama.cpp, LocalAI, KoboldCpp) |

## Requirements

- Debian, Fedora or Arch

## Installation

```bash
git clone https://github.com/miqcasrag/ai-manager.git
cd ai-manager
chmod +x ai-manager.sh
./ai-manager.sh
```

Then go to **Setup > Install** and choose the server and the client.

## Usage

```bash
./ai-manager.sh              # main menu
./ai-manager.sh server       # start/stop, status, logs
./ai-manager.sh models       # download, remove, test models
./ai-manager.sh network      # home network and Tailscale access
./ai-manager.sh agents       # web search, personal agent on Telegram
./ai-manager.sh setup        # install, update, uninstall
```

Run `./ai-manager.sh <section> --help` for each section's commands.

## Features

### 1. Server
- Start, stop, restart, status (also shown on the main menu) and logs.

### 2. Models
- Download models by use (general chat, coding, fast answers, images):
  the list marks which fit in this machine's RAM and recommends the best
  one that does. Or search for more: ollama.com (Ollama), Hugging Face
  (llama.cpp, KoboldCpp, ik_llama.cpp) or LocalAI's gallery.
- The recommended models come from [models.list](models.list), read from
  GitHub when the model menu opens, so the list stays current without
  updating the script. Once a day each model is checked where it's
  downloaded from: ones that are gone are hidden, and sizes are updated.
- Remove models and test their speed (picture models make a test
  picture). With KoboldCpp, the picture model loads together with the
  chat model.
- How long a model stays in RAM after the last message, and the context
  size.
- CPU priority (Low by default): the server gives way to other services
  while they need the CPU, and uses the whole CPU when they don't. The
  chat page and its databases always run with Low priority.
  Optional hard CPU limit.
- Graphics card on/off, detected automatically: NVIDIA (CUDA, installs
  the NVIDIA Container Toolkit if needed), AMD (ROCm / Vulkan) or Intel
  (Vulkan / oneAPI; llama.cpp, LocalAI and KoboldCpp).

### 3. Network
Access from other devices: `http://<home IP>:<port>` on
your home network and `http://<Tailscale IP>:<port>` through Tailscale.
Home network access can be turned off to keep it Tailscale-only. HTTP by
default or HTTPS (by name, lets the phone install it as an app). Also
opens or closes LibreChat sign-ups: close them once your account exists.

### 4. Agents
Agents are AIs with tools: they decide when to search the web, read a
page and answer with what they found. Web search (optional, off by
default) adds a private [SearXNG](https://github.com/searxng/searxng)
that only this machine can reach:
- **LibreChat** — through an MCP server
  ([mcp-searxng](https://github.com/ihor-sokoliuk/mcp-searxng)) with
  two tools, search the web and read a page, for chats and for agents
  (side panel > Agents).
- **Open WebUI** — the Web Search toggle in each chat (3 results, no
  embedding step, quicker on CPU).

**Personal agent** (optional), in its own container:
[ZeroClaw](https://github.com/zeroclaw-labs/zeroclaw) (light, works with
every server), [OpenClaw](https://github.com/openclaw/openclaw) (very
complete, best with Ollama) or
[Hermes](https://github.com/NousResearch/hermes-agent) (learns skills
and remembers; needs a 64K context, slow on CPU). You chat with it on
Telegram (create a bot with @BotFather, paste its token and pair your
account) or, with OpenClaw and Hermes, on WhatsApp (linked as a
WhatsApp Web device by scanning a QR code: unofficial, best on a
separate number). Only your account can use it.

The agent is isolated: it runs in an internal Docker network with no way
out of its own, where it reaches only the server, SearXNG and the MCP
server. Telegram, WhatsApp and the web go through a small proxy
(Squid) that refuses private addresses, so it can't reach the home
network, Tailscale or other services on this machine. It runs as your
user and keeps its memory and files in `ai/data/agent`. Nothing is
opened to the internet: it connects out.

Works best with models that use tools well (gpt-oss 20B, Qwen3.6
35B-A3B) and a context of 16K or more; KoboldCpp's tool use is limited.

### 5. Setup
- **Install** — Docker, the server and client you choose, a first model
  and access from other devices.
- **Update** — the script itself (from this repository), then the
  latest server and client images. The main menu checks for a new
  version of the script every time it opens (in the background) and
  shows it, also in Setup; without a connection the check is skipped.
- **Uninstall** — full removal of the containers, images, models and data.

## Notes

- Everything runs in containers named `ai-*` with its data in `ai/` next
  to the script, independent of any other AI service on the machine.
- Nothing is exposed to the internet. The server only listens on
  `127.0.0.1` unless its own page is the client; llama.cpp, LocalAI and
  KoboldCpp are protected by an API key, LocalAI's page also by accounts, and
  LibreChat's database by its own password.
- The first account created in the client is the administrator.
- ik_llama.cpp is compiled on this machine for its CPU (15-30 minutes,
  the CPU at full load meanwhile); Setup > Update offers to rebuild it.
  It needs an x86-64 CPU with AVX2 (Intel since 2013, AMD Ryzen).

## Disclaimer

This script was written with the help of an AI assistant. Review it
before running it on your system and use it at your own risk.
