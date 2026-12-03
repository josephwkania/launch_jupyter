# shellcheck shell=bash
# launch_jupyter configuration
#
# Copy this file to one of:
#   <directory of the launch_jupyter script>/config.sh   site-wide defaults (admins)
#   ~/.config/launch_jupyter/config.sh                   your own defaults
# or point LAUNCH_JUPYTER_CONFIG at any file. The user file is read after the
# site file, and command-line options override both. Every setting is
# optional; anything left unset uses the default shown.

# Host users SSH to from outside the cluster; used as the jump host in the
# printed tunnel command. Default: the host the job was submitted from.
# LJ_LOGIN_HOST=login.example.org

# --vscode mode: the Host pattern printed in the suggested ~/.ssh/config entry.
# A pattern that matches all compute nodes (e.g. 'node*') means users only
# set up ssh once. Default: the name of the node the job landed on.
# LJ_SSH_HOST_PATTERN='node*'

# Slurm partition(s), comma separated. Default: jupyter,main
# LJ_PARTITION=jupyter,main

# Default resources. Defaults: 8 CPUs, 64G, 12 hours
# LJ_CPUS=8
# LJ_MEM=64G
# LJ_TIME=12:00:00

# Environment module to load when jupyter-lab is not already on the user's
# PATH, plus an optional extra module path. Default: none (the user must
# activate an environment with JupyterLab first).
# LJ_MODULEPATH=/opt/modulefiles
# LJ_MODULE=python/jupyter

# --code-server mode (optional): module that provides code-server, loaded
# when code-server is not already on the user's PATH. Uses LJ_MODULEPATH too.
# Default: none (users need code-server in their own environment).
# LJ_CODE_SERVER_MODULE=code-server

# Where launcher-mode job logs go. Default: ~/.local/state/launch_jupyter
# LJ_LOG_DIR="$HOME/.local/state/launch_jupyter"

# Launcher logs older than this many days are deleted at the next launch
# (they hold the tokens and passwords of old sessions). 0 keeps them all.
# Default: 30
# LJ_LOG_KEEP_DAYS=30

# End the job after this many minutes with no activity. 0 turns it off; users
# can override with -i/--idle-timeout. Default: 0 (off)
#   Jupyter:      idle kernels and terminals are culled, then the server stops
#   code-server:  its own idle timeout
#   --vscode:     no VS Code server has been running on the node
# LJ_IDLE_TIMEOUT=0

# A note printed with the connection details, e.g. site rules or where to get
# help. May span several lines. Default: none
# LJ_SITE_MESSAGE='Scratch is purged after 30 days. Help: help@example.org'

# Seconds to wait for Jupyter to start before giving up waiting (the job is
# left running). Default: 600
# LJ_WAIT=600
