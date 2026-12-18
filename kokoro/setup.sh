#!/bin/bash
# Sets up the local Kokoro text-to-speech model for Clicky. Safe to rerun.
set -euo pipefail

KOKORO_DIRECTORY="$HOME/Library/Application Support/Clicky/kokoro"
PYTHON_BINARY="/opt/homebrew/bin/python3.12"
MODEL_FILE_NAME="kokoro-v1.0.onnx"
VOICES_FILE_NAME="voices-v1.0.bin"
MODEL_FILES_BASE_URL="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0"

mkdir -p "$KOKORO_DIRECTORY"

if [ ! -x "$PYTHON_BINARY" ]; then
    echo "Python 3.12 not found at $PYTHON_BINARY. Run: brew install python@3.12" >&2
    exit 1
fi

if [ ! -x "$KOKORO_DIRECTORY/venv/bin/python" ]; then
    echo "Creating virtual environment..."
    "$PYTHON_BINARY" -m venv "$KOKORO_DIRECTORY/venv"
fi

"$KOKORO_DIRECTORY/venv/bin/pip" install --upgrade pip
"$KOKORO_DIRECTORY/venv/bin/pip" install "kokoro-onnx==0.6.1"

download_if_missing() {
    local file_name="$1"
    local final_path="$KOKORO_DIRECTORY/$file_name"
    if [ -f "$final_path" ]; then
        echo "$file_name already downloaded."
        return
    fi
    echo "Downloading $file_name..."
    curl -fL --retry 3 -o "$final_path.partial" "$MODEL_FILES_BASE_URL/$file_name"
    mv "$final_path.partial" "$final_path"
}

download_if_missing "$MODEL_FILE_NAME"
download_if_missing "$VOICES_FILE_NAME"

echo
echo "Kokoro is set up:"
echo "  Folder:  $KOKORO_DIRECTORY"
echo "  Python:  $KOKORO_DIRECTORY/venv/bin/python"
echo "  Model:   $KOKORO_DIRECTORY/$MODEL_FILE_NAME"
echo "  Voices:  $KOKORO_DIRECTORY/$VOICES_FILE_NAME"
