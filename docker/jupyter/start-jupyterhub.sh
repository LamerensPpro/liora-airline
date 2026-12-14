#!/bin/bash
set -e


echo "pascal:${JUPYTER_PASSWORD_PASCAL}" | chpasswd

exec jupyterhub -f /etc/jupyterhub/jupyterhub_config.py