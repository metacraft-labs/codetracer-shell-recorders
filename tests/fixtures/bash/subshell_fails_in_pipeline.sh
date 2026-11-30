#!/usr/bin/env bash
# A failing subshell as the last element of a pipeline: Bash runs the ERR
# action for the element and again for the pipeline, and both ERRORs name
# the subshell.
false | ( exit 6 )
echo end
