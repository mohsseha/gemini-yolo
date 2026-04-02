# Gemini CLI Container Setup (gemini-yolo)

This project provides a wrapper for running the Gemini CLI in an isolated, containerized environment using a host-side overlay filesystem.

## Features

- Mounts the host's home directory (`/home/$USER`) as an **overlay filesystem**. This means the agent can see all files in your home directory (read-only), but any modifications it makes during the run are stored in a temporary overlay, protecting the host system from accidental changes.
- Mounts the **current working directory** (`$PWD`) as **read-write**, so outputs, codebase changes, and files created in the active project persist on the host.
- Mounts `~/.gemini` as **read-only** (`:ro`). The CLI will read global configurations and API keys but will forget any "memory" generated during the session once the container is destroyed.
- Mounts the host's `/var/run/docker.sock` and sets `GEMINI_SANDBOX=docker` inside the container so the CLI can spin up its own safe tool sandboxes.
- Forwards necessary environment variables (e.g., `GEMINI_API_KEY`, `GOOGLE_APPLICATION_CREDENTIALS`, etc.) down to the container automatically.

## Usage

Make sure Docker is installed on your system.

```bash
./gemini-yolo.sh "Your prompt here"
```

Example:
```bash
./gemini-yolo.sh "Please create a simple python script"
```
