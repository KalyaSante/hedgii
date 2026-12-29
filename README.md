# 🦔 Hedgii - Your Kawaii Backup Guardian

[![CI](https://github.com/KalyaSante/hedgii/actions/workflows/ci.yml/badge.svg)](https://github.com/KalyaSante/hedgii/actions/workflows/ci.yml)

<div align="center">
  <img src="https://img.shields.io/badge/Status-Protecting%20Your%20Data-brightgreen?style=for-the-badge&logo=data:image/svg+xml;base64,PHN2ZyB3aWR0aD0iMjQiIGhlaWdodD0iMjQiIHZpZXdCb3g9IjAgMCAyNCAyNCIgZmlsbD0ibm9uZSIgeG1sbnM9Imh0dHA6Ly93d3cudzMub3JnLzIwMDAvc3ZnIj4KPHBhdGggZD0iTTEyIDJMMTMuMDkgOC4yNkwyMCA5TDEzLjA5IDE1Ljc0TDEyIDIyTDEwLjkxIDE1Ljc0TDQgOUwxMC45MSA4LjI2TDEyIDJaIiBmaWxsPSJjdXJyZW50Q29sb3IiLz4KPC9zdmc+Cg=="/>
  <img src="https://img.shields.io/badge/Made%20with-Bash%20%26%20Love-ff69b4?style=for-the-badge"/>
  <img src="https://img.shields.io/badge/Encryption-GPG%20AES256-red?style=for-the-badge"/>
  <img src="https://img.shields.io/badge/Cloud-OneDrive%20Ready-0078d4?style=for-the-badge"/>
</div>

<div align="center">
  <h3>✨ The most adorable yet secure backup solution for Linux servers ✨</h3>
  <p><em>Hedgii curls up around your precious data to keep it safe! (｡◕‿◕｡)</em></p>
</div>

---

## 🔄 Sync Clients

Hedgii supports multiple sync clients for maximum flexibility:

### **🎯 Auto-Detection (Recommended)**
Hedgii automatically chooses the best available sync client:
- **OneDrive client** for OneDrive (more stable, faster)
- **rclone** for other cloud providers or as fallback

### **🌥️ Supported Sync Methods**

#### **rclone (Universal)**
- Supports 40+ cloud providers
- Battle-tested and reliable
- Great for multi-cloud setups

```bash
# Configure rclone
rclone config

# Test connection
rclone ls onedrive:
```

#### **OneDrive Client (OneDrive Optimized)**
- Dedicated OneDrive client by abraunegg
- Better performance for OneDrive
- Native Linux integration

```bash
# Setup OneDrive client
hedgii setup-onedrive

# Or use the wizard
hedgii setup-sync
```

### **🔧 Sync Configuration**

```json
{
  "settings": {
    "sync_method": "auto",           // auto, rclone, or onedrive
    "cloud_provider": "onedrive",    // Helps auto-detection
    
    // rclone settings
    "rclone_remote": "onedrive:hedgii-backups/",
    "rclone_config": "/etc/hedgii/rclone.conf",  // used via --config for every rclone call
    "rclone_timeout": 60,                        // seconds, for connection/write tests
    
    // OneDrive client settings
    "onedrive_backup_dir": "hedgii-backups",
    "onedrive_config_dir": "/etc/hedgii/onedrive"
  }
}
```

### **☁️ rclone Setup (headless servers)**

Hedgii runs as root from cron and always passes `--config /etc/hedgii/rclone.conf`
(`settings.rclone_config`, `root:root`, `chmod 600`), so cron and `sudo hedgii test-sync`
use the same config. If only `/root/.config/rclone/rclone.conf` exists, Hedgii offers to copy it.

```bash
sudo hedgii setup-rclone   # runs rclone config, then a write/read/delete probe
sudo hedgii test-sync      # re-test the configured remote (writes .hedgii-probe-<date>)
```

On a server without a browser, answer `n` to **"Use auto config?"**, then on a machine with a
browser run `rclone authorize "drive"` (or `"onedrive"`) and paste the token back.

**Google Drive**: create your own OAuth client (Google Cloud Console → APIs & Services →
enable Drive API → OAuth consent screen → Credentials → OAuth client ID, type *Desktop app*)
and give `client_id`/`client_secret` to `rclone config`. The shared rclone client is rate-limited.
Move the consent screen from *Testing* to *In production*: apps in Testing mode have tokens that
expire every 7 days and backups silently stop. The "app not verified" warning during
authorization is expected for your own app.

**OneDrive**: using your own `client_id` (Azure app registration) is recommended.

If a token expires (`invalid_grant`, `token expired`, `401`), Hedgii prints:
`rclone config reconnect <remote>: --config /etc/hedgii/rclone.conf`.

---

## 🌟 Why Choose Hedgii?

Hedgii isn't just another backup script - it's your kawaii guardian that protects your data with the determination of a protective hedgehog! 🦔

### 🎯 **Core Features**
- **🔐 Military-grade encryption** with GPG AES-256, or post-quantum public keys with [age](#-age-mode-post-quantum-public-keys) (no decryption key on the server)
- **📁 Intelligent file detection** - automatically handles files and directories
- **🔧 Custom command execution** - database dumps, system exports, and more
- **☁️ Cloud-ready** with rclone integration (OneDrive, Google Drive, Dropbox, S3)
- **🎨 Kawaii logging** - because backup logs should be cute too!
- **⚡ Timeout protection** - no more hanging scripts
- **📊 Comprehensive reporting** - know exactly what was backed up

### 🚀 **Advanced Capabilities**
- **Multi-sync support** - rclone AND abraunegg/onedrive compatibility
- **Auto-detection** - automatically chooses the best sync method
- **Custom script execution** for database dumps and exports
- **Flexible JSON configuration** - no more hardcoded paths
- **Intelligent error handling** with continue-on-error options
- **Staging directory management** - clean and organized
- **Locked second copy** on an S3 bucket with Object Lock, that the server itself [can't erase](#-locked-second-copy-s3-object-lock)
- **Automatic cleanup** of old local backups (configurable `retention`, never deletes archives that were not uploaded)
- **Interactive setup wizard** for sync clients
- **Detailed logging** with kawaii emojis for easy reading

---

## 🚀 Quick Start

### **Installer**
```bash
git clone https://github.com/KalyaSante/hedgii.git
cd hedgii
sudo ./install.sh   # dependencies, config, encryption (gpg or age), cron (backup + weekly verify)
```

`install.sh` copies files from the checkout, so it can't be piped from `curl`.

### **Manual Installation**
```bash
# Clone the kawaii repository
git clone https://github.com/KalyaSante/hedgii.git
cd hedgii

# Make hedgii executable
chmod +x hedgii.sh

# Create configuration directory
sudo mkdir -p /etc/hedgii

# Copy example configuration
sudo cp config/hedgii_config.json.example /etc/hedgii/hedgii_config.json

# Set up GPG passphrase (or public keys: see "age Mode")
echo "your_super_secret_passphrase" | sudo tee /etc/hedgii/gpg_passphrase
sudo chmod 600 /etc/hedgii/gpg_passphrase

# Configure rclone for your cloud storage (writes /etc/hedgii/rclone.conf)
sudo ./hedgii.sh setup-rclone
```

### **First Backup**
```bash
# Test your configuration
sudo ./hedgii.sh validate-config

# Test custom commands only
sudo ./hedgii.sh test-commands

# Run your first backup! 🎉
sudo ./hedgii.sh curl
```

### **Exit Codes**
`hedgii curl` ends with a one-line `SUMMARY` log (status, duration, size, destination) and one of these exit codes (`verify` uses 0, 1, 5, 6 and 7):

| Code | Meaning |
| --- | --- |
| 0 | Backup created and uploaded |
| 1 | Configuration error or missing dependency |
| 2 | Collection failure (blocking custom_command: `continue_on_error: false`) |
| 3 | Compression or encryption failure, or (age mode) the new archive did not pass its control: nothing is kept, sent or pruned |
| 4 | Upload failure, to the main destination or to an extra one (archive kept locally). The others got it |
| 5 | Another run already in progress (`flock` on `/var/lock/hedgii.lock`, override with `HEDGII_LOCK_FILE`) |
| 6 | `hedgii verify`: the archive could not be downloaded, decrypted or checked, or its checksum differs |
| 7 | Not enough free space (see `min_free_space_ratio`): nothing was copied, or `verify` downloaded nothing |
| 8 | Backup created and uploaded but **incomplete**: a source is missing, empty or not entirely readable, or a required command (database dump) failed. Retention is suspended. Also `hedgii prune` while it is suspended |

---

## 📋 Configuration

Hedgii uses a comprehensive JSON configuration file that gives you full control over your backup process. The configuration is located at `/etc/hedgii/hedgii_config.json`.

### 🗂️ **Configuration Structure**

```json
{
  "backup_sources": [...],
  "custom_commands": [...],
  "settings": {...},
  "exclusions": [...]
}
```

---

### 📁 **backup_sources** - File & Directory Sources

Define which files and directories to include in your backup:

```json
{
  "backup_sources": [
    {
      "source": "/var/www/html",
      "destination": "web/html",
      "description": "🌐 Main website files"
    },
    {
      "source": "/etc/nginx/sites-available",
      "destination": "config/nginx",
      "description": "⚙️ Nginx configuration"
    }
  ]
}
```

**Parameters:**
- `source` *(string, required)*: Absolute path to file or directory to backup
- `destination` *(string, required)*: Relative path in backup archive (no leading slash). Give each source its own: a destination that goes through a symbolic link of another source (`web/uploads` when the site holds a link `uploads`) or leaves the archive (`../x`) can't be used, nor, in `direct` mode, one inside another source. The data is then saved in `hedgii_relocated/`, with an `[ERROR]` in the log and a note in the backup report
- `description` *(string, required)*: Human-readable description for logs (kawaii emojis encouraged! ✨)
- `allow_empty` *(boolean, optional)*: Set it to `true` for a directory that may normally hold no file. By default an empty source is taken for an unmounted disk, and suspends [retention](#-retention---backup-retention)

**Notes:**
- Directories are copied recursively with `rsync`
- Automatic exclusions apply (see exclusions section)
- Source paths are validated before backup

---

### 🔧 **custom_commands** - Dynamic Data Collection

Execute commands to capture database dumps, system state, and more:

```json
{
  "custom_commands": [
    {
      "command": "mysqldump --all-databases --single-transaction --routines --triggers",
      "description": "📊 Complete MySQL database dump",
      "output_file": "databases/mysql_full_dump.sql",
      "timeout": 600,
      "working_dir": "/tmp",
      "continue_on_error": false
    },
    {
      "command": "docker ps -a --format 'table {{.Names}}\\t{{.Status}}'",
      "description": "🐳 Docker containers status",
      "output_file": "system/docker_status.txt",
      "timeout": 60,
      "working_dir": "/tmp",
      "continue_on_error": true
    }
  ]
}
```

**Parameters:**
- `command` *(string, required)*: Shell command to execute
- `description` *(string, required)*: Human-readable description for logs
- `output_file` *(string, required)*: Relative path where command output is saved
- `timeout` *(integer, optional)*: Maximum execution time in seconds (default: 300)
- `working_dir` *(string, optional)*: Directory to execute command in (default: "/tmp")
- `continue_on_error` *(boolean, optional)*: Whether to continue backup if command fails (default: true). Older versions silently ignored an explicit `false`; it is now honored, so a failing blocking command (e.g. `mysqldump` on a server without MySQL) stops the backup with exit code 2
- `require_output` *(boolean, optional)*: This output matters: the command fails if stdout is empty or if any part of a pipe fails (`mysqldump | gzip`), and a failure makes the backup incomplete, which suspends [retention](#-retention---backup-retention). Default: true when `output_file` ends with `.sql`, `.dump` or `.archive`. Other dumps and archives (`.rdb`, `.bson`, `.ldif`, `.sqlite`, `.db`, `.tar`, `.tgz`, `.zip`, `.gz`, `.zst`, `.xz`, `.bz2`...) work the same way, except that an empty output makes the backup incomplete without failing the command. `false` turns all of this off. For an output that may be empty while failures still count, use `"allow_empty": true` instead. Only stdout is written to `output_file`; stderr is logged (last 20 lines) and never mixed into the dump
- `stderr_file` *(string, optional)*: Relative path in the archive where the command's stderr is kept

**Command Examples:**
```json
// Database dumps
{
  "command": "pg_dumpall --clean --if-exists",
  "description": "🐘 PostgreSQL full dump",
  "output_file": "databases/postgresql_dump.sql",
  "timeout": 900
}

// System information
{
  "command": "systemctl list-units --type=service --state=active --no-pager",
  "description": "🔧 Active system services",
  "output_file": "system/active_services.txt"
}

// Application-specific
{
  "command": "composer show --installed --format=json",
  "description": "🎼 Composer dependencies",
  "output_file": "development/composer_packages.json",
  "working_dir": "/var/www/html"
}
```

---

### ⚙️ **settings** - Core Configuration

Control Hedgii's behavior and sync options:

```json
{
  "settings": {
    "staging_dir": "/tmp/hedgii_staging",
    "backup_dir": "/var/backups/hedgii",
    "encryption": "gpg",
    "encrypt_passphrase_file": "/etc/hedgii/gpg_passphrase",
    "age_recipients_file": "/etc/hedgii/recipients.txt",
    "compression_format": "zip",
    
    "sync_method": "auto",
    "cloud_provider": "onedrive",
    
    "rclone_remote": "onedrive:hedgii-backups/",
    
    "onedrive_backup_dir": "hedgii-backups",
    "onedrive_config_dir": "/etc/hedgii/onedrive"
  }
}
```

#### **🧹 retention** - Backup Retention

```json
"retention": {
  "local_keep_last": 3,
  "local_keep_days": 7,
  "remote_keep_days": 0
}
```

- **One remote folder per server** (`onedrive:hedgii-backups/my-server/`): `remote_keep_days` applies to every archive of the folder, whoever made
  it. The installer sets it up for new installations. With several configurations on a server, one folder each.
  **Update every server before using subfolders**: until version 2.0.3, `remote_keep_days` also deletes the old archives of the subfolders, so a server
  left on the old version, with the parent folder as its remote, would delete the archives of the others.
- **An incomplete backup deletes nothing.** It is still made and sent, but local and remote retention are suspended, `hedgii prune` included, and the run
  ends with exit code 8, a failure ping and a warning message, because the older archives may be the only complete ones. A backup is incomplete when:
  - a source is missing, could not be copied entirely, or holds unreadable files;
  - a source directory holds no file at all, as the mount point of an unmounted disk does, or every file is excluded. If it's normal: `"allow_empty": true` on this source;
  - a command whose output is required failed: dumps and archives by default, see `require_output`. Other commands with
    `continue_on_error: true` don't count;
  - there is nothing to back up: `backup_sources` and `custom_commands` are empty, or misspelled.

  The report inside the archive says what it lacks, and `decrypt.sh` and `verify` repeat it (except files that turned out to be unreadable while
  archiving: only the log of the backup has them).

  Retention applies again after a complete backup (or once with `hedgii prune --force`). Remove obsolete sources and dumps from the configuration, or it
  stays suspended; if their data only exists in old archives, copy one elsewhere first. `hedgii validate-config` lists missing and empty sources.
  A mount point with a few files left in it, or a disk mounted inside a source (`/srv/data` with the source `/srv`), is not detected: give each disk
  its own source.
  Configurations that share a `backup_dir` share this suspension.
- After a verified upload, the archive is marked with an `<archive>.uploaded` file.
- Local purge deletes only *uploaded* archives beyond the newest `local_keep_last` **and** older than `local_keep_days`.
- When an extra destination could not be served, the last archive it missed is kept too, until a newer one gets there.
- An archive that was never uploaded is **never** deleted automatically; it is reported as `WARN` at each run, by `hedgii peek` and `hedgii-doctor`.
- `remote_keep_days` (`0` = disabled): with rclone, runs `rclone delete <remote> --min-age <N>d --include '/hedgii_backup_*'` (this folder only, not its subfolders). Not supported with the OneDrive client (a warning is logged).
- The copy placed in the OneDrive sync folder is always removed after each run.
- `.gpg` and `.age` archives are counted together, newest first.
- `hedgii prune [--dry-run|--force]` applies the policy on demand; `hedgii peek` shows archive count and disk usage.

#### **🗂️ Backup & Storage Settings**

- `staging_dir` *(string, optional)*: Temporary directory for backup preparation
  - Default: `"/tmp/hedgii_staging"`
  - Used as a prefix: each run gets its own private `<staging_dir>.XXXXXX` directory
  - Removed at the end of every run, failed or not

- `staging_mode` *(string, optional)*: How directory sources reach the archive
  - **`"copy"`** (default): copied to staging with rsync, then archived. Needs the size of the sources twice on disk while the run lasts (staging + archive)
  - **`"direct"`**: archived in place, without a copy. Staging only holds the custom command outputs and single files. Exclusions behave the same (the file list comes from an rsync dry run). Files are read while the services keep writing them, exactly as rsync would in copy mode. Needs `perl` (to decode rsync's file list). Sockets, FIFOs and devices are skipped. With `"zip"`, file names containing a newline can't be stored and are skipped with an error (use `tar.gz`). A file that vanishes between the listing and the archiving (rotated log, temp file) or can't be read is left out with a WARN giving the count; the run ends as a ⚠️ warning, and `verify` accepts that gap in direct-mode archives

- `min_free_space_ratio` *(number, optional)*: Free space margin checked before a run
  - Default: `1.2`. `0` disables the check
  - Before collecting anything, Hedgii estimates the size of the sources (after exclusions) and stops with exit code 7 if staging (copy mode) or `backup_dir` has less than size × ratio available (both together when they share a filesystem). The archive is assumed incompressible
  - A second check runs before archiving, with the real staging size (custom command outputs included)

- `backup_dir` *(string, optional)*: Local directory for encrypted backup files
  - Default: `"/var/backups/hedgii"`
  - Directory is created if it doesn't exist
  - Should have sufficient space for temporary encrypted files

- `encryption` *(string, optional)*: How archives are encrypted
  - **`"gpg"`** (default): AES-256 with the passphrase of `encrypt_passphrase_file`, which also decrypts
  - **`"age"`**: post-quantum public keys of `age_recipients_file`. The server can't decrypt. See [age Mode](#-age-mode-post-quantum-public-keys)
  - Any other value is refused (exit code 1)

- `age_recipients_file` *(string, `age` mode)*: File with the public keys (`age1pq1...`), one per line, `#` for comments
  - Default: `"/etc/hedgii/recipients.txt"`
  - Each key can restore the backups on its own: put the main one and a spare one
  - A missing or empty file, a private key, a classic (non post-quantum) key or a mistyped key stops the run before anything is collected (exit code 1). Check with `hedgii validate-config`

- `encrypt_passphrase_file` *(string, required in `gpg` mode)*: Path to GPG passphrase file
  - Must be readable by hedgii user only (chmod 600)
  - Contains plain text passphrase for GPG encryption
  - Example setup: `echo "your_passphrase" | sudo tee /etc/hedgii/gpg_passphrase && sudo chmod 600 /etc/hedgii/gpg_passphrase`

- `compression_format` *(string, optional)*: Archive format before encryption
  - Options: `"zip"` or `"tar.gz"`
  - Default: `"tar.gz"`
  - **`"zip"`**: Windows-friendly, better integration, native support
  - **`"tar.gz"`**: Unix-standard, better compression, preserves permissions
  - Affects output filename: `hedgii_backup_YYYYMMDD_HHMMSS_HOST.{zip|tar.gz}.{gpg|age}` (older archives have no `_HOST`)

#### **☁️ Sync Method Configuration**

- `sync_method` *(string, optional)*: Which sync client to use
  - Options: `"auto"`, `"rclone"`, `"onedrive"`
  - Default: `"auto"`
  - **`"auto"`**: Automatically detects and chooses best available client
  - **`"rclone"`**: Force use of rclone (universal, 40+ cloud providers)
  - **`"onedrive"`**: Force use of OneDrive client (OneDrive-optimized)

- `cloud_provider` *(string, optional)*: Helps auto-detection choose optimal client
  - Options: `"onedrive"`, `"googledrive"`, `"dropbox"`, etc.
  - Default: `"onedrive"`
  - Used when `sync_method` is `"auto"`

#### **🔄 rclone Configuration**

- `rclone_remote` *(string, optional)*: rclone remote path for uploads
  - Format: `"remote_name:path/"`
  - Default: `"onedrive:hedgii-backups/"`
  - Configure remotes with: `rclone config`
  - Test with: `rclone ls remote_name:`

#### **📤 OneDrive Client Configuration**

- `onedrive_backup_dir` *(string, optional)*: Directory name in OneDrive
  - Default: `"hedgii-backups"`
  - Created automatically if it doesn't exist
  - All backups stored in this folder

- `onedrive_config_dir` *(string, optional)*: Local OneDrive client config directory
  - Default: `"/etc/hedgii/onedrive"`
  - Contains OneDrive client configuration and sync cache
  - Created during `hedgii setup-onedrive`

#### **🧊 extra_destinations** - Locked Second Copy

- `extra_destinations` *(list, optional)*: other places that get the archive, less often, and where Hedgii only ever writes. Made for a bucket
  that this server can't erase: see [Locked Second Copy](#-locked-second-copy-s3-object-lock). Without it, nothing changes.
  Add it **inside your `settings` block**: with a second one, JSON only keeps the last

```json
"settings": {
  "extra_destinations": [
    {
      "name": "cold-archive",
      "rclone_remote": "s3cold:my-bucket/my-server/",
      "every_days": 7,
      "storage_class": "GLACIER",
      "append_only": true
    }
  ]
}
```

| Option | Meaning |
| --- | --- |
| `name` *(required)* | Letters, digits, `-` and `_`. Used in the logs, the notifications and the state files |
| `rclone_remote` *(required)* | rclone remote and folder, always through rclone, whatever `sync_method` is. Not the folder of the main destination |
| `every_days` *(required)* | Send when the last **successful** send is at least that many calendar days old. A server that was off catches up at its next backup. A new `rclone_remote` is served at the next backup |
| `storage_class` | S3 storage class (`GLACIER`...). Default: the one of the bucket or of the rclone remote |
| `append_only` *(required)* | Must be `true`: Hedgii never reads, lists or purges anything there. An ordinary second destination is not supported |

An unknown option or a mistake is refused by `hedgii validate-config`. During a backup, the main copy is still sent and the run ends with exit code 4.

---

### 🚫 **exclusions** - File Exclusion Patterns

Patterns to exclude from all backups (applied to both file sources and custom command outputs):

```json
{
  "exclusions": [
    "*.tmp",
    "*.log.old",
    "node_modules",
    ".git",
    "*.cache",
    ".DS_Store",
    "Thumbs.db"
  ]
}
```

**Parameters:**
- Array of glob patterns (shell wildcards)
- Applied during `rsync` and `zip` operations
- Case-sensitive matching
- Relative to source directories

**Common Exclusion Patterns:**
```json
[
  // Temporary files
  "*.tmp", "*.temp", "*.swp", "*~",
  
  // Logs (keep current, exclude rotated)
  "*.log.old", "*.log.[0-9]*", "*.log.gz",
  
  // Development
  "node_modules", ".git", ".svn", ".hg",
  "vendor", "bower_components",
  
  // Cache directories
  "*.cache", "cache/*", ".cache",
  
  // OS files
  ".DS_Store", "Thumbs.db", "desktop.ini",
  
  // Build artifacts
  "dist", "build", "*.min.js", "*.min.css"
]
```

---

### 🎯 **Complete Configuration Examples**

#### **Web Server with Database**
```json
{
  "backup_sources": [
    {
      "source": "/var/www/html",
      "destination": "web/html",
      "description": "🌐 Main website files"
    },
    {
      "source": "/etc/nginx",
      "destination": "config/nginx",
      "description": "⚙️ Nginx configuration"
    },
    {
      "source": "/etc/ssl/certs/mydomain.crt",
      "destination": "security/ssl_cert.crt",
      "description": "🔐 SSL certificate"
    }
  ],
  "custom_commands": [
    {
      "command": "mysqldump --all-databases --single-transaction --routines --triggers",
      "description": "📊 Complete MySQL database dump",
      "output_file": "databases/mysql_full_dump.sql",
      "timeout": 600,
      "continue_on_error": false
    },
    {
      "command": "nginx -T",
      "description": "🔧 Nginx configuration test and dump",
      "output_file": "config/nginx_full_config.txt",
      "timeout": 30
    }
  ],
  "settings": {
    "compression_format": "zip",
    "sync_method": "auto",
    "cloud_provider": "onedrive"
  },
  "exclusions": [
    "*.log.old", "*.tmp", "cache/*", ".git"
  ]
}
```

#### **Development Environment**
```json
{
  "backup_sources": [
    {
      "source": "/home/developer/projects",
      "destination": "projects",
      "description": "💻 Development projects"
    },
    {
      "source": "/home/developer/.ssh",
      "destination": "security/ssh",
      "description": "🔐 SSH keys and config"
    }
  ],
  "custom_commands": [
    {
      "command": "git log --oneline --graph -20",
      "description": "🌳 Recent git commits",
      "output_file": "git/recent_commits.txt",
      "working_dir": "/home/developer/projects/main-project",
      "timeout": 30
    },
    {
      "command": "npm list --depth=0 --json",
      "description": "📦 NPM dependencies",
      "output_file": "dependencies/npm_packages.json",
      "working_dir": "/home/developer/projects/frontend",
      "continue_on_error": true
    },
    {
      "command": "docker images --format 'table {{.Repository}}:{{.Tag}}\\t{{.Size}}\\t{{.CreatedAt}}'",
      "description": "🐳 Docker images inventory",
      "output_file": "system/docker_images.txt",
      "timeout": 60
    }
  ],
  "settings": {
    "compression_format": "zip",
    "sync_method": "rclone",
    "rclone_remote": "googledrive:backups/dev-machine/"
  },
  "exclusions": [
    "node_modules", ".git", "dist", "build", 
    "*.log", "*.tmp", ".cache", "vendor"
  ]
}
```

#### **Docker Production Server**
```json
{
  "backup_sources": [
    {
      "source": "/opt/docker-compose",
      "destination": "docker/compose",
      "description": "🐳 Docker compose files"
    },
    {
      "source": "/var/lib/docker/volumes",
      "destination": "docker/volumes",
      "description": "💾 Docker persistent volumes"
    }
  ],
  "custom_commands": [
    {
      "command": "docker-compose config",
      "description": "🔧 Docker compose configuration",
      "output_file": "docker/resolved_compose.yml",
      "working_dir": "/opt/docker-compose",
      "timeout": 60
    },
    {
      "command": "docker system df -v",
      "description": "📊 Docker system usage",
      "output_file": "system/docker_usage.txt",
      "timeout": 30
    },
    {
      "command": "docker network ls && docker volume ls",
      "description": "🌐 Docker networks and volumes",
      "output_file": "docker/resources.txt",
      "timeout": 30
    }
  ],
  "settings": {
    "compression_format": "tar.gz",
    "sync_method": "auto"
  }
}
```

---

### ⚡ **Configuration Management Commands**

```bash
# 📝 Edit configuration with nano
sudo hedgii edit-config

# ✅ Validate configuration syntax
sudo hedgii validate-config

# 📦 Check current compression format
sudo hedgii compression-info

# 🔐 Change GPG passphrase
sudo hedgii change-passphrase

# 🧪 Test custom commands without full backup
sudo hedgii test-commands
```

---

### 🔍 **Configuration Validation**

Hedgii automatically validates your configuration:

- **JSON syntax** - Must be valid JSON
- **Required fields** - Source, destination, description for sources
- **Path validation** - Source paths must exist and be readable
- **Command syntax** - Custom commands are validated before execution
- **Timeout values** - Must be positive integers
- **File permissions** - Passphrase file must be secure (600 permissions)

**Common Validation Errors:**
```bash
# Invalid JSON
hedgii validate-config
# Output: ✗ Configuration JSON is invalid

# Missing required field
# Output: ✗ backup_sources[0].source is missing

# Invalid path
# Output: ⚠️ Source not found: /nonexistent/path
```

---

## 🎮 Commands

Hedgii comes with several kawaii commands to manage your backups:

```bash
# 🦔 Main backup command
sudo hedgii curl

# 👀 Check backup status
sudo hedgii peek

# 🧹 Apply retention policy (list only with --dry-run)
sudo hedgii prune [--dry-run|--force]

# 🔍 Prove the latest backup is restorable (download, decrypt, test, compare with the report)
sudo hedgii verify [--remote|--local] [--archive NAME]
# age mode: compares checksums, the full check needs the private key, from a trusted machine
hedgii verify --identity hedgii.key [--remote|--local] [--archive NAME]

# 📣 Send a test message on every configured notification channel
sudo hedgii test-notify

# 🛡️ View protection status
sudo hedgii guard

# 🧪 Test custom commands without full backup
sudo hedgii test-commands

# ✅ Validate configuration file
sudo hedgii validate-config

# 📝 Edit configuration with nano
sudo hedgii edit-config

# 🔐 Change GPG encryption passphrase (gpg mode)
sudo hedgii change-passphrase

# 📦 Show current compression format information
sudo hedgii compression-info
```

### **🔄 Sync Commands**

```bash
# 🧪 Test available sync clients
sudo hedgii test-sync

# 🔧 Interactive sync setup wizard
sudo hedgii setup-sync

# ☁️ Guided rclone setup (headless OAuth) + write test
sudo hedgii setup-rclone

# 📤 Setup OneDrive client specifically
sudo hedgii setup-onedrive

# 📊 Show sync clients status
sudo hedgii sync-status
```

---

## 🗂️ Example Configurations

### **Web Server Backup**
```json
{
  "backup_sources": [
    {
      "source": "/var/www",
      "destination": "web",
      "description": "🌐 Website files"
    },
    {
      "source": "/etc/nginx",
      "destination": "config/nginx",
      "description": "⚙️ Nginx configuration"
    }
  ],
  "custom_commands": [
    {
      "command": "mysqldump --all-databases --single-transaction",
      "description": "📊 MySQL databases",
      "output_file": "databases/mysql.sql",
      "timeout": 600
    }
  ]
}
```

### **Development Environment**
```json
{
  "backup_sources": [
    {
      "source": "/home/developer/projects",
      "destination": "projects",
      "description": "💻 Development projects"
    }
  ],
  "custom_commands": [
    {
      "command": "git log --oneline -10",
      "description": "🌳 Recent commits",
      "output_file": "git/recent_commits.txt",
      "working_dir": "/home/developer/projects/main-project"
    },
    {
      "command": "composer show --installed",
      "description": "🎼 PHP dependencies",
      "output_file": "dependencies/composer.txt",
      "working_dir": "/home/developer/projects/main-project"
    }
  ]
}
```

---

## 🔧 Advanced Usage

### **Sync Client Setup**

#### **Option 1: OneDrive Client (Recommended for OneDrive)**
```bash
# Install OneDrive client (done automatically by installer)
# Or manually: https://github.com/abraunegg/onedrive

# Setup with Hedgii
sudo hedgii setup-onedrive

# Test connection
sudo hedgii test-sync
```

#### **Option 2: rclone (Universal)**
```bash
# Configure rclone
rclone config

# Test connection
rclone ls onedrive:

# Update Hedgii config to use rclone
sudo hedgii setup-sync
```

#### **Option 3: Auto-Detection (Best of Both)**
```json
{
  "settings": {
    "sync_method": "auto",
    "cloud_provider": "onedrive"
  }
}
```

### **Automated Backups with Cron**
```bash
# Daily backup at 2 AM (configured automatically)
# Check with: cat /etc/cron.d/hedgii-backup

# Manual cron setup if needed
# PATH: cron's default one has no /usr/local/bin, where age and rclone may be installed
printf '%s\n' 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
  '0 2 * * * root /usr/local/bin/hedgii curl >> /var/log/hedgii/cron.log 2>&1' | sudo tee /etc/cron.d/hedgii-backup
```

### **Custom Scripts Integration**
Hedgii can execute any shell command as part of your backup:

```json
{
  "custom_commands": [
    {
      "command": "docker ps -a --format 'table {{.Names}}\\t{{.Status}}'",
      "description": "🐳 Docker containers status",
      "output_file": "system/docker_status.txt"
    },
    {
      "command": "systemctl list-units --type=service --state=active",
      "description": "🔧 Active system services",
      "output_file": "system/services.txt"
    }
  ]
}
```

---

## 🛡️ Security Features

### **🔐 Encryption**
- **GPG AES-256 encryption** for all backup archives (`gpg` mode), with a passphrase stored on the server
- **Post-quantum public key encryption** (`age` mode), with no decryption key on the server
- **No plain text data** ever touches cloud storage

### **🧬 age Mode (post-quantum public keys)**

In `gpg` mode the same passphrase encrypts and decrypts, so it has to be readable on every server:
whoever takes the server can read all its backups. In `age` mode the server only holds public keys
(hybrid ML-KEM-768 + X25519, so an archive captured today stays unreadable for a future quantum
computer). The private key is generated on **your** computer and never leaves your hands.

⚠️ **No private key, no restore.** Nobody can recover it, the server included. Generate a spare
pair, store both in different places, and test a restore before trusting the setup.

#### **1. Generate the keys, on your own computer**

Get [age](https://github.com/FiloSottile/age/releases) 1.3.1 or later (`brew install age` on macOS;
on Linux, `sudo bash scripts/install-age.sh` installs the pinned version after checking its SHA-256;
on Windows, the `windows-amd64.zip` of the release). Then, in a terminal:

```bash
age-keygen -pq -o hedgii.key              # private key (AGE-SECRET-KEY-PQ-1...)
age-keygen -y -o hedgii.pub hedgii.key    # public key: 1 line age1pq1... (about 1960 characters)
age-keygen -pq -o hedgii-spare.key        # same for the spare pair
age-keygen -y -o hedgii-spare.pub hedgii-spare.key
```

On Windows, write `.\age-keygen.exe`, and keep `-o`: a PowerShell `>` redirect writes UTF-16, which is refused.

#### **2. Store the private keys, in at least two places that are not your servers**

Only the `AGE-SECRET-KEY-PQ-1...` line of the file matters (77 characters; the `#` lines are comments): a password
manager, an offline USB stick and a printed copy in a safe place all work. To keep a file protected by a passphrase:
`age -p -o hedgii.key.age hedgii.key` (Hedgii and age read it directly and ask for the passphrase). To keep it off the disk of your computer too,
give it through a pipe: `--identity <(your-password-manager show hedgii-key)`.
Never copy a private key to a server, not even to test.

#### **3. Set up the server, with the public keys only**

```bash
# From your computer: the two .pub files, nothing else
scp hedgii.pub hedgii-spare.pub SERVER:

# On the server, from the Hedgii checkout
sudo bash scripts/install-age.sh          # age >= 1.3.1 (Debian 13 has 1.2.1)
cat ~/hedgii.pub ~/hedgii-spare.pub | sudo tee /etc/hedgii/recipients.txt
```

In `/etc/hedgii/hedgii_config.json`: `"encryption": "age"` and
`"age_recipients_file": "/etc/hedgii/recipients.txt"`. Then:

```bash
sudo hedgii validate-config               # refuses anything but post-quantum public keys
sudo hedgii curl
```

`validate-config`, the log and the report of each backup show the id of each key. To compare it with yours:
`age-keygen -y hedgii.key | tr -d '\n' | sha256sum | cut -c1-16`.

#### **4. Restore once, from your computer, with the private key only**

This is the only proof that **your** private key opens **your** backups. See
[Restoring a Backup](#️-restoring-a-backup).

#### **What each run checks**

The archive is encrypted for your public keys plus a single-use control key, then decrypted entirely
with that key (and listed, for TAR.GZ). Only then does it get its final name, a recorded SHA-256,
and an upload; until that point it is a `.partial.XXXXXX` file that nothing counts as a backup. The control
key only exists in the memory of the backup process: it is never written to disk, logged or passed as
an argument, and disappears with the process, even with `kill -9`. If the encryption, the control or the
upload fails, or if the run is interrupted, the exit code is not zero and no older backup is deleted.

#### **Moving from gpg to age**

1. Before switching, raise `retention.local_keep_days` (90 for instance): with the default settings, your local
   `.gpg` archives are gone after a week, and they are your only safety net if the new key is wrong.
2. Follow steps 1 to 4 above. Leave `encrypt_passphrase_file` in the configuration: `verify` needs it for the `.gpg`
   archives. Retention, `peek` and `verify` handle both types side by side.
3. Once the restore of step 4 works, set `local_keep_days` back.
4. Keep the old passphrase offline until the last `.gpg` archive is gone, remote included. Then delete it from the servers, with the
   `gpg_passphrase.backup.*` files left by `change-passphrase`. `hedgii-doctor` reminds you.

#### **What it does not protect from**

- **Deletion**: a compromised server can still write to its remote storage, so it can delete or replace backups. Add a
  [locked second copy](#-locked-second-copy-s3-object-lock).
- **Forgery**: anyone who has the public key can create a valid archive. Decrypting proves that an archive is complete, not who made it.
- **What the server sees**: it reads the data in clear while it backs it up.

### **🧊 Locked Second Copy (S3 Object Lock)**

A server that can write to its remote storage can usually delete there too: whoever takes the server can erase its backups before asking for
a ransom. An extra destination on a bucket with **Object Lock in compliance mode** closes that door: until the end of the lock, nobody can delete these
archives, the owner of the account included.

At each run the archive of the day goes to the main destination, then to every extra destination that is due. It is the same file: already
encrypted, and controlled in `age` mode. When one of them fails, the others are still served, and the run ends in error (exit code 4) with its name in the
notification. An incomplete backup (exit code 8) is not sent there: the next complete one is.

#### **1. The bucket, from your computer**

Hedgii neither creates nor configures it. Example with Scaleway:

1. Create the bucket with [versioning and Object Lock](https://www.scaleway.com/en/docs/object-storage/how-to/use-object-lock/), then set a
   **default retention** in `COMPLIANCE` mode (180 days for instance). ⚠️ It can't be shortened afterwards: try with 1 day on a test bucket first.
2. Add [lifecycle rules](https://www.scaleway.com/en/docs/object-storage/api-cli/lifecycle-rules-api/): expiration a little after the end of the lock, **for the
   non-current versions too** (or they are billed forever), and abort incomplete multipart uploads after 7 days.
3. Set a budget alert on the account: a compromised server can't delete, but it can still send large files, billed until the end of their lock.

#### **2. Two keys**

- **Deposit key**, for the servers. With a [bucket policy](https://www.scaleway.com/en/docs/object-storage/api-cli/bucket-policy/) that only allows it `s3:PutObject` on
  `my-bucket/*`. The policy must also name yourself and the restore key: what it doesn't allow is refused. ⚠️ An IAM permission such as `ObjectStorageObjectsWrite` is not enough: it also allows changing the retention rule of the bucket.
  One key can serve all the servers, each in its own folder.
- **Restore key**, allowed to list, read and restore. It stays on your computer, **never on a server**.

On the server, with rclone 1.60 or later (Ubuntu 22.04 and Debian 11 ship an older one, which fails), declare the remote in the `rclone.conf` that Hedgii already uses: `settings.rclone_config`, or else `/etc/hedgii/rclone.conf`, or else `/root/.config/rclone/rclone.conf`.
⚠️ Don't create the second one while the main copy uses the third: Hedgii would no longer find its remote. The file holds the keys: `chmod 600`.
`provider` matters: Scaleway accepts 1,000 parts per file, and rclone sizes them accordingly.

```ini
[s3cold]
type = s3
provider = Scaleway
access_key_id = DEPOSIT_KEY
secret_access_key = DEPOSIT_SECRET
region = fr-par
endpoint = s3.fr-par.scw.cloud
```

Then `sudo hedgii validate-config` and `sudo hedgii curl`: the first run is due at once, and it is the only real test, since a test file
would stay locked. `hedgii sync-status` and `hedgii-doctor` show the last send, the next one and what is late, without contacting the bucket.

#### **3. Restore**

From your computer, with the restore key in `s3restore:` (`rclone config`). A cold archive has to be thawed first, which takes
[minutes to a day](https://www.scaleway.com/en/docs/object-storage/storage-classes/restore-from-glacier/):

```bash
rclone lsl s3restore:my-bucket/my-server
rclone backend restore s3restore:my-bucket/my-server --include ARCHIVE -o priority=Standard -o lifetime=7
rclone copy s3restore:my-bucket/my-server/ARCHIVE .      # fails until it is thawed: try again later
```

Then as usual, see [Restoring a Backup](#️-restoring-a-backup). Try it once before you rely on it.

**After an intrusion**, the archive you want may hide behind a fake one of the same name, that the commands above would fetch. List all the versions
(the older ones have their date before the last extension: `hedgii_backup_....tar.gz-vDATE-TIME.age`), and give the exact name of the right one:

```bash
rclone lsl --s3-versions s3restore:my-bucket/my-server
rclone --s3-versions backend restore s3restore:my-bucket/my-server --include 'OLDER_VERSION' -o priority=Standard -o lifetime=7
rclone copy --s3-versions s3restore:my-bucket/my-server . --include 'OLDER_VERSION'
ls -l    # the file must be there: rclone may copy nothing without an error
```

#### **What it does not protect from**

- **Fake archives.** A compromised server can add archives, even under the name of an existing one. The real one is still there, as an older version (see above). Keep a long retention, and distrust what was sent after the intrusion.
- **The bill.** With the deposit key, one can also choose a longer lock for the files one sends, billed until its end. Hedgii never does; revoke the key
  after an intrusion.
- **A leaked key or passphrase.** Nobody can withdraw these archives. In `gpg` mode the passphrase is on every server: prefer the [age mode](#-age-mode-post-quantum-public-keys)
  before the first send. Keep the old private keys and passphrases as long as the locked archives.
- **Your own mistakes.** What is sent stays until the end of the lock, including personal data that somebody asks you to erase. Choose the retention accordingly.
- **A silent server.** Hedgii warns when an archive is less than half the size of the previous one sent, but a compromised server can keep quiet: check the
  bucket from your computer now and then.

`hedgii verify` does not check this copy, since the server can't read it. rclone sends an MD5 with each upload, or with each part above 200 MB, that the
storage compares with what it received. That is the only proof of arrival, since nothing can be read back: restore one now and then. When an upload fails,
rclone may ask the storage to drop it, which the deposit key refuses; the lifecycle rule cleans up. If the answer to a complete upload gets lost, it is sent again: a duplicate, billed twice, rather than a hole.
Large archives need some memory: about 4 × (size / 1000).

State files in `backup_dir`: `hedgii_sent.*` (last send) and `hedgii_waiting.*` (archive not sent yet). If they are lost, the next backup is simply sent.
Delete `hedgii_sent.*` yourself when the bucket behind the same `rclone_remote` changes (other account, other region, bucket created again): Hedgii can't see it.

### **🔒 Access Control**
- Configuration files secured with proper permissions
- Staging directories cleaned after each backup
- Logs contain no sensitive information

### **🚨 Safety Measures**
- Timeout protection prevents hanging processes
- Error handling with optional fail-safe modes
- Validation of all configurations before execution
- Comprehensive logging for audit trails

---

## 🔔 Notifications

Add a `notifications` block to your config (see `config/hedgii_config.json.example`):

- `on`: levels that trigger a message (`failure`, `warning`, `success`)
- `discord_webhook` (or `discord_webhook_file` to read it from a `chmod 600` file)
- `telegram.bot_token_file` (`chmod 600`) and `telegram.chat_id`
- `ping_url`: healthchecks.io / Uptime Kuma push URL (`/start`, success, `/fail`)

Messages include host, duration, archive size, destination, exit code and last errors.
A notification failure is logged as WARN and never fails the backup.
Validate with `hedgii test-notify`.

A successful run is reported as `warning` when it logged an `[ERROR]` (a non-blocking command
failed, for instance), when the backup is incomplete (exit code 8) or when an older archive is still waiting to be uploaded.

## ♻️ Restoring a Backup

Archives are `hedgii_backup_YYYYMMDD_HHMMSS_HOST.{zip|tar.gz}.{gpg|age}`, in `backup_dir` and on the remote
(older ones have no `_HOST`).
`scripts/decrypt.sh` detects the format and the encryption (from the name, or from the content).

#### **`.age` archives (age mode)**

From your computer, with the archive and your private key, nothing else:
```bash
rclone copy onedrive:hedgii-backups/my-server/hedgii_backup_20261018_020000_HOST.zip.age .
bash scripts/decrypt.sh --identity hedgii.key hedgii_backup_20261018_020000_HOST.zip.age ./restored
```

Without the script (on Windows for instance, with `.\age.exe`):
`age -d -i hedgii.key -o backup.zip FILE.zip.age`, then open `backup.zip` (or `tar -xzf` for a `.tar.gz`).
If age prints an error, don't use the output: it is incomplete.

#### **`.gpg` archives (gpg mode)**

**On the server (Hedgii config present)**: the passphrase file comes from the config.
```bash
sudo ./scripts/decrypt.sh /var/backups/hedgii/hedgii_backup_20261018_020000.zip.gpg /tmp/restore
```

**On any other machine (no Hedgii config)**: fetch the archive, then give the passphrase file.
```bash
rclone copy onedrive:hedgii-backups/hedgii_backup_20261018_020000.zip.gpg .
./scripts/decrypt.sh --passphrase-file ./passphrase hedgii_backup_20261018_020000.zip.gpg ./restored
```

Without the script: `gpg --decrypt FILE.gpg > archive`, then `unzip archive` or `tar -xzf archive`.

In both cases, `hedgii_backup_report.txt` at the root of the archive lists what it contains; databases are in
the `output_file` paths of the custom commands (`databases/...`).

## 🔍 Restore Tests

`hedgii verify` takes the newest archive (from the rclone remote by default, `--local` for
`backup_dir`, `--archive NAME` for a given one) into a private temp dir next to `staging_dir`,
runs `unzip -t` / `tar -t`, and checks that it holds at least as many files (hard links included)
as its embedded `hedgii_backup_report.txt`. TAR.GZ archives are decrypted as a stream, so verify
needs no more disk than the downloaded `.gpg` (nothing at all with `--local`); ZIP needs a
decrypted copy as well. That space is checked first (`min_free_space_ratio`, exit code 7). The temp dir is removed on every exit path, the result goes
through the notifications, and it exits 6 on failure. The installer offers a weekly cron entry
(`/etc/cron.d/hedgii-backup`). With the OneDrive client (upload-only), it checks the local archive.

**age mode**: the server can't decrypt, so `hedgii verify` compares the archive with the SHA-256 recorded when it was created and
fully decrypted (`hedgii_checksums.*.sha256` in `backup_dir`, kept after the local archive is pruned). By default it checks the last archive
made by **this** machine, and fails when it is not on the remote. The remote archive is read as a stream,
without using disk space. This proves that the archive is intact, **not** that your private key opens it: run the full check
now and then from a trusted Linux machine (or WSL), with `jq`, `rclone` and age installed. It only needs a small configuration file:

```bash
echo '{"settings": {"encryption": "age", "rclone_remote": "onedrive:hedgii-backups/my-server/",
  "rclone_config": "'"$HOME"'/.config/rclone/rclone.conf", "sync_method": "rclone",
  "backup_dir": "'"$HOME"'/hedgii-verify"}}' > hedgii-verify.json
export HEDGII_CONFIG_FILE="$PWD/hedgii-verify.json" HEDGII_LOG_FILE="$PWD/hedgii-verify.log" HEDGII_LOCK_FILE=/tmp/hedgii-verify.lock
bash hedgii.sh verify --identity hedgii.key
```


## 📊 Monitoring & Reporting

Every Hedgii backup includes:
- **📈 Backup statistics** (file count, sizes, duration)
- **📋 Detailed inventory** of backed up files
- **🔧 Custom command outputs** and their results
- **⚙️ Configuration snapshot** used for the backup
- **🎯 Success/failure status** for each operation

---

## 🐛 Troubleshooting

### **Common Issues**

**❌ "Config file not found"**
```bash
# Make sure config file exists
sudo cp config/hedgii_config.json.example /etc/hedgii/hedgii_config.json
```

**❌ "GPG encryption failed"**
```bash
# Check passphrase file
sudo cat /etc/hedgii/gpg_passphrase
sudo chmod 600 /etc/hedgii/gpg_passphrase
```

**❌ "post-quantum keys need 1.3.1 or later" / "Missing dependency: age"**
```bash
# The age package of the distribution is too old: install the pinned one in /usr/local/bin
sudo bash scripts/install-age.sh
```

**❌ "No checksum recorded here for ..."** (`verify`, age mode)
The archive was made by another machine, or `hedgii_checksums.*.sha256` was lost. Run the full check
from a trusted machine: `hedgii verify --identity hedgii.key --archive NAME`.

**❌ "Custom command timeout"**
```bash
# Increase timeout in config or optimize command
# Test command manually first
sudo hedgii test-commands
```

**❌ "rclone upload failed" / "rclone remote not configured"**
```bash
# Tests the configured remote (exact name) with a write/read/delete probe
sudo hedgii test-sync
# Hedgii only reads settings.rclone_config (default /etc/hedgii/rclone.conf), not your user's rclone.conf
sudo hedgii setup-rclone
# "invalid_grant" / "token expired": refresh the OAuth token
sudo rclone config reconnect onedrive: --config /etc/hedgii/rclone.conf
```
A WARN "Using legacy rclone config /root/.config/rclone/rclone.conf" means the install predates
`rclone_config`: run `sudo hedgii setup-rclone` once to move it. Google Drive tokens of an OAuth
app left in "Testing" mode expire after 7 days (see the headless rclone section above).

**❌ "Another Hedgii run is already in progress" (exit 5)**
```bash
# A backup or verify is running (or a stuck process holds /var/lock/hedgii.lock)
pgrep -af hedgii
```

**❌ "Not enough free space" (exit 7)**
```bash
sudo hedgii prune --dry-run   # what retention would remove
sudo hedgii peek              # archives, uploaded or not, and disk usage
```
Or set `"staging_mode": "direct"` to skip the staging copy, or lower `min_free_space_ratio`.

**⚠️ "N file(s) vanished ..."**
A file was deleted or rotated while the backup ran (logs, caches, temp files): it is left out,
everything else is backed up and uploaded. If it's always the same directory, exclude it.

**❌ "Archive never uploaded (kept)"**
Hedgii never deletes an archive that was not uploaded. Re-upload it (`rclone copy FILE remote:`),
the next run will see it on the remote and mark it, or delete it by hand if it's not needed.

### **Debug Mode**
```bash
# Run with verbose logging
bash -x hedgii.sh curl
```

---

## 🤝 Contributing

Hedgii welcomes contributions from fellow kawaii coding enthusiasts! (≧◡≦)

### **How to Contribute**
1. Fork the repository
2. Create a feature branch (`git checkout -b feature/amazing-feature`)
3. Commit your changes (`git commit -m 'Add amazing kawaii feature'`)
4. Push to the branch (`git push origin feature/amazing-feature`)
5. Open a Pull Request

### **Releases**
Releases are automatic: bump `version` (`build: vX.Y.Z` on `dev`), merge into `master`, and once
CI is green the `Release` job tags the merge commit `vX.Y.Z` and publishes a GitHub release with
the commit list since the previous one. Pushes to `master` that don't change `version` release
nothing, and any version bump left without a release is caught up by the next run.

### **Development Setup**
```bash
git clone https://github.com/your-username/hedgii.git
cd hedgii
chmod +x hedgii.sh
# Start coding! 🎉
```

---

## 📝 License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

---

## 🙏 Acknowledgments

- **🦔 Hedgehogs** - for inspiring the protective nature of this backup solution
- **🌸 Kawaii Culture** - for making technology more adorable
- **💻 Open Source Community** - for sharing knowledge and tools
- **🔐 GPG Team** - for providing rock-solid encryption
- **🧬 [age](https://github.com/FiloSottile/age)** - for simple post-quantum encryption

---

## 💖 Support Hedgii

If Hedgii has saved your precious data, consider:
- ⭐ **Starring** this repository
- 🐛 **Reporting bugs** you encounter
- 💡 **Suggesting features** you'd love to see
- 🔧 **Contributing code** to make Hedgii even better
- 📢 **Sharing** with other developers who need backups

---

<div align="center">
  <h3>🦔 Hedgii is always watching over your data! ✨</h3>
  <p><em>Made with ❤️ and lots of kawaii energy by <a href="https://github.com/damienmarill">Damien Marill</a></em></p>
  <p><strong>Remember: A backed-up hedgehog is a happy hedgehog! (｡◕‿◕｡)</strong></p>
</div>
