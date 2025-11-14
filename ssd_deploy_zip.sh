#!/bin/bash

# Script to package deploy folder into a compressed archive and copy to /home/remote

# Get the script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="${SCRIPT_DIR}/deploy"
TARGET_DIR="/home/shared"

# Check if deploy directory exists
if [ ! -d "$DEPLOY_DIR" ]; then
    echo "Error: deploy directory not found at $DEPLOY_DIR"
    exit 1
fi

# Generate archive name with date and build number (format: verYYYYMMDD_buildNN_deploy.zip)
DATE_STR=$(date +%Y%m%d)

# Find the highest build number for today
BUILD_NO=1
shopt -s nullglob  # Make globs return empty if no matches
for existing_zip in "${SCRIPT_DIR}"/ver${DATE_STR}_build*_deploy.zip; do
    # Extract build number from filename (verYYYYMMDD_buildNN_deploy.zip)
    existing_build=$(basename "$existing_zip" | sed -n "s/ver${DATE_STR}_build\([0-9]*\)_deploy.zip/\1/p")
    if [ -n "$existing_build" ] && [ "$existing_build" -ge "$BUILD_NO" ]; then
        BUILD_NO=$((existing_build + 1))
    fi
done
shopt -u nullglob  # Restore default behavior

# Format build number with zero padding (e.g., 01, 02, ..., 10)
BUILD_NO_STR=$(printf "%02d" "$BUILD_NO")
ARCHIVE_NAME="ver${DATE_STR}_build${BUILD_NO_STR}_deploy.zip"
ARCHIVE_PATH="${SCRIPT_DIR}/${ARCHIVE_NAME}"

# Remove build and source symlinks in modules directories (they point to linux source)
echo "Removing build and source symlinks in modules directories..."
find "$DEPLOY_DIR" -type l \( -name "build" -o -name "source" \) -path "*/lib/modules/*" -delete 2>/dev/null

# Create the archive with fast compression
echo "Creating archive: $ARCHIVE_NAME"
cd "$SCRIPT_DIR"

# Use 7z for faster compression (creates zip format, much faster than zip command)
# -mx=1: fastest compression, -mm=Deflate: zip-compatible format, -bb1: show progress
if command -v 7z >/dev/null 2>&1; then
    echo "Using 7z for fast compression..."
    7z a -tzip -mx=1 -mm=Deflate -bb1 "$ARCHIVE_NAME" deploy/
else
    # Fallback to zip with fastest compression level
    echo "Using zip with fastest compression..."
    zip -1 -r "$ARCHIVE_NAME" deploy/
fi

if [ $? -ne 0 ]; then
    echo "Error: Failed to create archive"
    exit 1
fi

# Check if target directory exists, create if not
if [ ! -d "$TARGET_DIR" ]; then
    echo "Creating target directory: $TARGET_DIR"
    mkdir -p "$TARGET_DIR"
    if [ $? -ne 0 ]; then
        echo "Error: Failed to create target directory $TARGET_DIR"
        exit 1
    fi
fi

# Copy archive to target directory
echo "Copying archive to $TARGET_DIR"
cp "$ARCHIVE_PATH" "$TARGET_DIR/"

if [ $? -ne 0 ]; then
    echo "Error: Failed to copy archive to $TARGET_DIR"
    exit 1
fi

echo "Successfully created and copied $ARCHIVE_NAME to $TARGET_DIR"
echo "Archive size: $(du -h "$ARCHIVE_PATH" | cut -f1)"
