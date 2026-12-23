#!/usr/bin/env bash
# Prints the recorder's test override of its pipeline-status probe as the
# script sees it: the recorder unsets it before the script runs.
echo "override=${_CT_BASH_RECORDER_TEST_PIPELINE_STATUS_LOST-unset}"
exit 0
