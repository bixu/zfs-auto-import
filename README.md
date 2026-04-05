# zfs-auto-import

macOS LaunchDaemon that watches for disk attach events and automatically imports
ZFS pools. If a pool requires a forced import, a native dialog prompts the user
before proceeding.

## Requirements

- macOS 12+
- [OpenZFS for macOS](https://openzfsonosx.org)

## Install

```sh
./build-installer.sh
sudo installer -pkg zfs-import-watcher-1.0.pkg -target /
```

When prompted, allow `zfs-import-watcher` to access files on removable volumes.

## Build from source

```sh
swiftc -framework DiskArbitration -framework Foundation \
  zfs-import-watcher.swift -o zfs-import-watcher
./build-installer.sh
```

## Logs

```sh
tail -f /var/log/zfs-import.log
```

## Uninstall

```sh
sudo launchctl bootout system/com.bixu.zfs.import-watcher
sudo rm /usr/local/bin/zfs-import-watcher
sudo rm /Library/LaunchDaemons/com.bixu.zfs.import-watcher.plist
```
