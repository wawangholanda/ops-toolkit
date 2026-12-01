#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
cd "$ROOT_DIR"

INVENTORY="ansible/inventory/dev/hosts.yml"
PLAYBOOK="ansible/playbooks/gitlab-runner.yml"
ANSIBLE_PLAYBOOK="${VIRTUAL_ENV:+$VIRTUAL_ENV/bin/ansible-playbook}"
STATE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/ops-toolkit"
STATE_FILE="$STATE_DIR/gitlab-runner-reg.json"

if [[ -z "${VIRTUAL_ENV:-}" || ! -x "$ANSIBLE_PLAYBOOK" ]]; then
  echo "ERROR: Aktifkan virtual environment yang berisi Ansible."
  echo "Contoh: source ../.venv/bin/activate"
  exit 1
fi

for cmd in ssh python mktemp; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "ERROR: Perintah '$cmd' tidak ditemukan."
    exit 1
  }
done

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
touch "$STATE_FILE"
chmod 600 "$STATE_FILE"

# State berada di luar repository, dengan permission ketat. Nilai rahasia
# tidak pernah dimasukkan ke argumen proses atau ditampilkan saat prompt.
state_get() {
  python - "$STATE_FILE" "$1" <<'PY'
import json, os, sys
path, key = sys.argv[1:3]
try:
    with open(path, encoding="utf-8") as f:
        value = json.load(f).get(key, "")
except (OSError, ValueError):
    value = ""
if value is not None:
    sys.stdout.write(str(value))
PY
}

state_set() {
  local key="$1" value="$2"
  printf '%s\0%s' "$key" "$value" | python - "$STATE_FILE" <<'PY'
import json, os, sys, tempfile
path = sys.argv[1]
raw = sys.stdin.buffer.read().split(b"\0", 1)
if len(raw) != 2:
    raise SystemExit("Invalid state input")
key, value = (part.decode() for part in raw)
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
except (OSError, ValueError):
    data = {}
data[key] = value
directory = os.path.dirname(path)
fd, temporary = tempfile.mkstemp(prefix=".runner-state-", dir=directory)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(temporary, path)
    os.chmod(path, 0o600)
finally:
    if os.path.exists(temporary):
        os.unlink(temporary)
PY
}

ask_value() {
  local variable="$1" key="$2" prompt="$3" secret="$4" default="${5:-}"
  local saved="" value="" choice=""
  saved="$(state_get "$key")"

  if [[ -n "$saved" ]]; then
    if [[ "$secret" == "true" ]]; then
      read -r -p "$prompt [Enter=gunakan tersimpan, n=ubah]: " choice
    else
      read -r -p "$prompt [tersimpan: $saved; Enter=gunakan, n=ubah]: " choice
    fi
    if [[ "$choice" =~ ^[Nn]$ ]]; then
      if [[ "$secret" == "true" ]]; then
        read -r -s -p "$prompt: " value
        echo
      else
        read -r -p "$prompt: " value
      fi
    else
      value="$saved"
    fi
  else
    if [[ "$secret" == "true" ]]; then
      read -r -s -p "$prompt: " value
      echo
    elif [[ -n "$default" ]]; then
      read -r -p "$prompt [$default]: " value
    else
      read -r -p "$prompt: " value
    fi
  fi

  if [[ -z "$value" && -n "$default" ]]; then
    value="$default"
  fi
  state_set "$key" "$value"
  printf -v "$variable" '%s' "$value"
}

echo "=== GitLab Runner Quick Start ==="
echo
echo "Jawaban terakhir dapat digunakan kembali."
echo "Token/password tidak ditampilkan saat memilih nilai tersimpan."
echo "State file: $STATE_FILE (permission 600; disimpan lokal tanpa enkripsi)."
echo

if [[ -f "$INVENTORY" ]]; then
  echo "Inventory lokal sudah ada: $INVENTORY"
  read -r -p "Timpa inventory lokal tersebut? [y/N] " overwrite
  [[ "$overwrite" =~ ^[Yy]$ ]] || exit 0
fi

ask_value server server "IP atau hostname server Runner" false
ask_value ssh_user ssh_user "Username SSH" false

[[ -n "$server" && -n "$ssh_user" ]] || {
  echo "ERROR: IP/hostname dan username SSH wajib diisi."
  exit 1
}

if [[ "$server" == "192.0.2."* ||
      "$server" == "198.51.100."* ||
      "$server" == "203.0.113."* ]]; then
  echo "ERROR: IP dokumentasi tidak boleh digunakan sebagai target."
  exit 1
fi

echo
ask_value executor executor "Executor (docker/shell)" false "docker"
case "$executor" in
  docker|shell) ;;
  *) echo "ERROR: Pilihan executor tidak valid."; exit 1 ;;
esac

echo
ask_value runner_name runner_name "Nama runner" false
[[ -n "$runner_name" ]] || {
  echo "ERROR: Nama runner wajib diisi."
  exit 1
}

ask_value runner_tags_input runner_tags "Tag runner (pisahkan dengan koma)" false
[[ -n "$runner_tags_input" ]] || {
  echo "ERROR: Minimal satu tag runner wajib diisi."
  exit 1
}

echo
ask_value gitlab_url gitlab_url "URL GitLab" false "https://gitlab.com"
if [[ ! "$gitlab_url" =~ ^https://[^/]+/?$ ]]; then
  echo "ERROR: Gunakan URL dasar HTTPS, misalnya https://gitlab.com"
  exit 1
fi

echo "Buat Runner di GitLab terlebih dahulu, lalu masukkan authentication token."
ask_value gitlab_token gitlab_token "GitLab Runner authentication token" true
[[ -n "$gitlab_token" ]] || {
  echo "ERROR: Token tidak boleh kosong."
  exit 1
}

echo
echo "Target  : $ssh_user@$server"
echo "Executor: $executor"
echo "GitLab  : $gitlab_url"
read -r -p "Lanjutkan? [y/N] " confirm
[[ "$confirm" =~ ^[Yy]$ ]] || {
  unset gitlab_token
  echo "Dibatalkan."
  exit 0
}

mkdir -p "$(dirname "$INVENTORY")"

echo
ask_value ssh_key_path ssh_key_path "Path private SSH key" false "~/.ssh/id_rsa"
if [[ "$ssh_key_path" == "~" ]]; then
  ssh_key_path="$HOME"
elif [[ "$ssh_key_path" == "~/"* ]]; then
  ssh_key_path="$HOME/${ssh_key_path#~/}"
fi

ssh_target="$ssh_user@$server"
ssh_auth="password"
ssh_password=""
sudo_password=""
auth_file=""
secret_file=""

cleanup() {
  rm -f -- "${secret_file:-}" "${auth_file:-}"
  unset gitlab_token ssh_password sudo_password
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -f "$ssh_key_path" && -r "$ssh_key_path" ]]; then
  echo "Memeriksa SSH menggunakan key: $ssh_key_path"

  if ssh -i "$ssh_key_path" \
      -o IdentitiesOnly=yes \
      -o BatchMode=yes \
      -o ConnectTimeout=8 \
      "$ssh_target" true; then
    ssh_auth="key"
    echo "SSH key berhasil."
    ask_value sudo_password sudo_password "Password sudo untuk $ssh_user" true
  else
    echo "SSH key gagal digunakan; beralih ke password SSH."
  fi
else
  echo "File SSH key tidak ditemukan atau tidak bisa dibaca: $ssh_key_path"
  echo "Menggunakan autentikasi password SSH."
fi

if [[ "$ssh_auth" == "password" ]]; then
  if ! command -v sshpass >/dev/null 2>&1; then
    echo "ERROR: sshpass belum terpasang."
    echo "Debian/Ubuntu/Kali: sudo apt install sshpass"
    exit 1
  fi

  ask_value ssh_password ssh_password "Password SSH (juga digunakan untuk sudo)" true
  [[ -n "$ssh_password" ]] || {
    echo "ERROR: Password tidak boleh kosong."
    exit 1
  }

  auth_file="$(mktemp "${TMPDIR:-/tmp}/mydevops-ssh-pass.XXXXXX")"
  chmod 600 "$auth_file"
  printf '%s\n' "$ssh_password" > "$auth_file"

  if ! sshpass -f "$auth_file" ssh \
      -o PreferredAuthentications=password,keyboard-interactive \
      -o PubkeyAuthentication=no \
      -o ConnectTimeout=8 \
      "$ssh_target" true; then
    echo "ERROR: Login SSH gagal."
    exit 1
  fi

  sudo_password="$ssh_password"
  state_set sudo_password "$sudo_password"
  echo "Login SSH berhasil."
fi

cat > "$INVENTORY" <<INVENTORY_EOF
---
all:
  children:
    gitlab_runners:
      hosts:
        runner01:
          ansible_host: "$server"
          ansible_user: "$ssh_user"
INVENTORY_EOF

if [[ "$ssh_auth" == "key" ]]; then
  printf '          ansible_ssh_private_key_file: "%s"\n' \
    "$ssh_key_path" >> "$INVENTORY"
fi
chmod 600 "$INVENTORY"

[[ -n "$sudo_password" ]] || {
  echo "ERROR: Password sudo tidak boleh kosong."
  exit 1
}

if [[ "$ssh_auth" == "password" ]] &&
   ! command -v sshpass >/dev/null 2>&1; then
  echo "ERROR: sshpass belum terpasang."
  unset gitlab_token
  exit 1
fi

secret_file="$(mktemp "${TMPDIR:-/tmp}/mydevops-runner-vars.XXXXXX")"
chmod 600 "$secret_file"

printf '%s\0%s\0%s\0%s\0%s\0%s\0%s' \
  "$gitlab_url" "$gitlab_token" "$executor" "$runner_name" \
  "$runner_tags_input" "$ssh_password" "$sudo_password" |
python -c '
import json, sys
url, token, executor, runner_name, tags_input, ssh_password, sudo_password = (
    sys.stdin.buffer.read().split(b"\0")
)
tags = [tag.strip() for tag in tags_input.decode().split(",") if tag.strip()]
if not tags:
    raise SystemExit("Minimal satu tag runner wajib diisi.")
data = {
    "gitlab_runner_gitlab_url": url.decode(),
    "gitlab_runner_auth_token": token.decode(),
    "gitlab_runner_executor": executor.decode(),
    "gitlab_runner_name": runner_name.decode(),
    "gitlab_runner_install_docker": executor == b"docker",
    "gitlab_runner_tags": tags,
    "ansible_become_password": sudo_password.decode(),
}
if ssh_password:
    data["ansible_password"] = ssh_password.decode()

with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(data, f)
    f.write("\n")
' "$secret_file"

unset gitlab_token

echo
echo "Memeriksa sintaks playbook..."
"$ANSIBLE_PLAYBOOK" -i "$INVENTORY" "$PLAYBOOK" --syntax-check

echo
echo "Memulai instalasi GitLab Runner."
echo "Password SSH dan sudo sudah disiapkan untuk Ansible."
echo

"$ANSIBLE_PLAYBOOK" \
  -i "$INVENTORY" \
  "$PLAYBOOK" \
  --extra-vars "@$secret_file"

echo
echo "Playbook selesai. Periksa hasil task di atas untuk memastikan Runner terdaftar."
