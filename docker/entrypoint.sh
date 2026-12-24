#!/bin/sh
# Two modes. As a GitHub Action the inputs arrive as INPUT_* env vars, so build the flags from them;
# otherwise (a plain `docker run`) pass the caller's arguments straight through, so they start with
# the command, as in `run --workspace ...`.
set -e
if [ -n "$INPUT_WORKSPACE" ]; then
  set -- run --workspace "$INPUT_WORKSPACE" --collection "$INPUT_COLLECTION" \
    --reporter "${INPUT_REPORTER:-junit}" --out "${INPUT_OUT:-dover-report.xml}"
  [ -n "$INPUT_FOLDER" ] && set -- "$@" --folder "$INPUT_FOLDER"
  [ -n "$INPUT_DATA" ] && set -- "$@" --data "$INPUT_DATA"
  [ -n "$INPUT_ITERATIONS" ] && [ "$INPUT_ITERATIONS" != "1" ] && set -- "$@" --iterations "$INPUT_ITERATIONS"
  [ -n "$INPUT_DELAY" ] && [ "$INPUT_DELAY" != "0" ] && set -- "$@" --delay "$INPUT_DELAY"
  [ -n "$INPUT_TIMEOUT" ] && [ "$INPUT_TIMEOUT" != "30000" ] && set -- "$@" --timeout "$INPUT_TIMEOUT"
  [ "$INPUT_BAIL" = "true" ] && set -- "$@" --bail
  [ "$INPUT_INSECURE" = "true" ] && set -- "$@" --insecure
  [ "$INPUT_ALLOW_FILES" = "true" ] && set -- "$@" --allow-files
fi
exec dov "$@"
