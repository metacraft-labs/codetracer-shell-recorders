#!/usr/bin/env bash
# Lists the functions exported to the programs the script starts
# (`declare -Fx`): those its caller exported, as when run without the
# recorder, and none of the launcher's or the recorder's, which
# `allexport` exported in SHELLOPTS would export as they are defined.
declare -Fx
