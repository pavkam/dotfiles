# Docker storage

Check `docker context show`, environment overrides and the daemon endpoint. Do not prune a remote daemon when the user wants space on the local machine. If Docker is available, use `docker system df -v`, `docker ps -a` and build activity to distinguish reclaimable caches from live or irreplaceable data.

- For approved build cache cleanup, use `docker builder prune` scoped to the intended builder and age. Rebuilding can be expensive.
- Review unused images before `docker image prune`. Broader pruning can remove local-only images with no registry copy.
- Volumes and stopped containers may contain databases or unique files. Require specific approval and check ownership and backups. Avoid blanket system or volume pruning.

On Docker Desktop, reclaimed space can remain inside the VM disk image. Recheck host free space separately. Never delete Docker.raw directly. Coordinate any restart with users of the daemon.
