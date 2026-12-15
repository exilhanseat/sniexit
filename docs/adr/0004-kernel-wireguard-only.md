# Kernel WireGuard only, no wireguard-go fallback

The Tunnel requires the host kernel's WireGuard module and fails with a clear error without it. Current VPS and
home-server kernels (Linux 5.6 and later) include it, and a userspace fallback would be a second code path tested nowhere.
Revisit only if the container has to run on a host without kernel WireGuard (e.g. OpenVZ/LXC).
