# Tears down the local kind cluster cleanly.
$ErrorActionPreference = 'Stop'
kind delete cluster --name releaseguard
