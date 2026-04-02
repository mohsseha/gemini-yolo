---
name: gemini-yolo-cli
description: Run the Gemini CLI agent in a safe, isolated container via an overlay filesystem. This allows running autonomous jobs without permanently altering your host system's configuration or history.
---

# Gemini YOLO CLI

**Why use this skill?**
This tool provides an isolated execution environment for the Gemini CLI. It sets up an overlay filesystem that protects the user's home directory (`~`) from modification while letting the agent read dotfiles and read/write in the current working directory. The `~/.gemini` memory is mounted read-only, ensuring ephemeral changes are forgotten.

## Usage

```bash
./src/gemini-yolo/gemini-yolo.sh "Your prompt here"
```

### File System Details

- **Home Directory (`~`)**: Masked with an overlay, providing a read-write view inside the container, but protecting the host.
- **Current Working Directory (`$PWD`)**: Direct read-write map to the host so code changes apply locally.
- **Config Directory (`~/.gemini`)**: Read-only map to prevent the CLI from persistently saving execution history, learned memory, or new skills during isolated runs.
