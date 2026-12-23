#!/bin/bash
# run-in.sh CMD...: run CMD as an ordinary user in a private mount namespace where the stand-ins cover the Linux tools
S=/tmp/claude-0/s/602639704036/scratchpad/mac
export STANDIN=/mnt/s STANDIN_REALPS=/mnt/s/real-ps SRC=$S
exec unshare -m -p -f --mount-proc --kill-child bash -c '
 mount -t tmpfs none /mnt; mkdir -p /mnt/u /mnt/w /mnt/s /mnt/home; cp $SRC/* /mnt/s/; chmod 755 /mnt /mnt/s /mnt/s/*; chown 1000:1000 /mnt/home
 mount -t overlay overlay -o lowerdir=/usr/bin,upperdir=/mnt/u,workdir=/mnt/w /usr/bin || exit 99
 chmod 755 /usr/bin
 for t in vm_stat notifyutil pmset osascript; do cp /mnt/s/$t /usr/bin/$t; done
 for t in ps stat top script; do mount --bind /mnt/s/$t /usr/bin/$t; done
 mount --bind /mnt/s/strict.pm $(cat /mnt/s/strict.path)
 mount --bind /mnt/s/sysctl /usr/sbin/sysctl
 mkdir /mnt/repo; cp -a "${TREE:-.}/." /mnt/repo/; chown -R 1000:1000 /mnt/repo; cd /mnt/repo
 export HOME=/mnt/home TMPDIR=/tmp GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="*"
 for v in ${!CLAUDE*}; do unset $v; done
 exec perl /mnt/s/init.pl setpriv --reuid=1000 --regid=1000 --clear-groups "$@"' x "$@"
