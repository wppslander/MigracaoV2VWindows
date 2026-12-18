#!/usr/bin/env bash
# ==============================================================================
# Script: migrate_pve_104_to_102.sh
# Finalidade: Orquestrar a migração PVE -> PVE da VM Windows Server 2016:
#             Origem  10.0.0.10 (pve-src)           -> VM 104 (rdp)
#             Destino 10.0.0.20 (pve-dest)-> VM 102 (winsrv-rdp)
# Execução:   Executar EXCLUSIVAMENTE no nó de origem (10.0.0.10) como root.
# ==============================================================================

set -euo pipefail

# --- Constantes de Configuração ---
# Ajuste as constantes abaixo para o seu ambiente antes de executar.
SRC_HOST="10.0.0.10"
SRC_HOSTNAME="pve-src"
SRC_VMID="104"
SRC_NAME="rdp"

DST_HOST="10.0.0.20"
DST_USER="root"
DST_HOSTNAME_PREFIX="pve-dest"
DST_VMID="102"
DST_NAME="winsrv-rdp"
DST_STORAGE="local-lvm"
MIN_FREE_GIB="1600"

EXPECTED_MAC="00:0C:29:AA:BB:CC"
EXPECTED_UUID="11111111-2222-3333-4444-555555555555"
EXPECTED_MACHINE="pc-q35-8.1"

ZSTD_THREADS="4"
ZSTD_LEVEL="1"
SHUTDOWN_TIMEOUT="300"

UNIT_NAME="migrate-104-to-102"
STATUS_LOG="/var/log/migrate-104-to-102-status.log"
VZDUMP_LOG="/var/log/migrate-104-to-102-vzdump.log"

SSH_OPTS=(
  -o BatchMode=yes
  -o ConnectTimeout=5
  -o ServerAliveInterval=30
  -o ServerAliveCountMax=6
)

ERRORS=0

# --- Helpers de Saída & Execução ---
log_info() { echo "[INFO] $*"; }
log_ok()   { echo "[OK]   $*"; }
log_warn() { echo "[AVISO] $*"; }
log_err()  { echo "[ERRO] $*" >&2; }

check_pass() { log_ok "$*"; }
check_fail() {
  log_err "$*"
  ERRORS=$((ERRORS + 1))
}

remote_ssh() {
  ssh -n "${SSH_OPTS[@]}" "${DST_USER}@${DST_HOST}" "$@"
}

require_root() {
  if [[ ${EUID} -ne 0 ]]; then
    log_err "Este script deve ser executado como root."
    exit 1
  fi
}

require_source_node() {
  local current_host
  current_host="$(hostname -s 2>/dev/null || true)"
  if [[ "$current_host" != "$SRC_HOSTNAME" ]] || ! ip -4 -o addr show 2>/dev/null | grep -q "${SRC_HOST}/"; then
    log_err "Este script deve rodar no nó de origem '${SRC_HOSTNAME}' (${SRC_HOST})."
    log_err "Host atual: '${current_host}'. Abortando para evitar execução no nó errado."
    exit 1
  fi
}

confirm_action() {
  local expected="$1"
  local reply=""
  read -r -p "Digite '${expected}' para confirmar e continuar: " reply || true
  if [[ "$reply" != "$expected" ]]; then
    log_warn "Confirmação não recebida ('${reply}'). Operação cancelada."
    exit 1
  fi
}

usage() {
  cat <<EOF
Uso: $(basename "$0") <subcomando>

Migração PVE -> PVE: VM ${SRC_VMID} (${SRC_NAME}) [${SRC_HOST}] -> VM ${DST_VMID} (${DST_NAME}) [${DST_HOST} / ${DST_STORAGE}]

Subcomandos:
  check      Valida acessos, VMIDs, snapshots, disco, Guest Agent e destino (somente leitura).
  start      Executa 'check', desliga VM ${SRC_VMID} com segurança e inicia stream em background.
  status     Exibe estado do serviço systemd, logs locais e situação da VM ${DST_VMID} no destino.
  finish     (Dia 2) Valida término/anti split-brain, renomeia, ativa discard=on e sobe VM ${DST_VMID}.
  rollback   (Contingência) Para VM ${DST_VMID} no destino e religa VM ${SRC_VMID} na origem.
  --help     Exibe esta ajuda.
EOF
}

# --- Subcomando: check ---
cmd_check() {
  ERRORS=0
  echo "=================================================================="
  echo " Validação Pré-Migração: VM ${SRC_VMID} (${SRC_NAME}) -> VM ${DST_VMID} (${DST_NAME})"
  echo "=================================================================="

  # 1. Root e nó de origem
  if [[ ${EUID} -eq 0 ]]; then
    check_pass "Executando como root."
  else
    check_fail "Este script deve ser executado como root."
  fi

  local current_host
  current_host="$(hostname -s 2>/dev/null || true)"
  if [[ "$current_host" == "$SRC_HOSTNAME" ]] && ip -4 -o addr show 2>/dev/null | grep -q "${SRC_HOST}/"; then
    check_pass "Identidade do nó de origem validada: ${current_host} (${SRC_HOST})."
  else
    check_fail "Nó atual '${current_host}' não corresponde à origem esperada '${SRC_HOSTNAME}' (${SRC_HOST})."
  fi

  # 2. Binários locais
  local missing_local=()
  local bin
  for bin in qm vzdump zstd systemd-run systemctl ssh awk grep; do
    if ! command -v "$bin" >/dev/null 2>&1; then
      missing_local+=("$bin")
    fi
  done
  if [[ ${#missing_local[@]} -eq 0 ]]; then
    check_pass "Binários locais presentes (qm, vzdump, zstd, systemd-run, systemctl, ssh, awk, grep)."
  else
    check_fail "Binários ausentes na origem: ${missing_local[*]}"
  fi

  # 3. VM na origem
  local src_cfg=""
  if src_cfg="$(qm config "$SRC_VMID" 2>/dev/null)"; then
    local actual_name
    actual_name="$(awk -F': ' '/^name:/ {print $2}' <<< "$src_cfg")"
    if [[ "$actual_name" == "$SRC_NAME" ]]; then
      check_pass "VM ${SRC_VMID} encontrada na origem com nome '${actual_name}'."
    else
      check_fail "VM ${SRC_VMID} na origem tem nome '${actual_name}' (esperado: '${SRC_NAME}')."
    fi

    # Snapshots pendentes
    local snap_count
    snap_count="$(qm listsnapshot "$SRC_VMID" 2>/dev/null | awk '!/->[[:space:]]+current([[:space:]]|$)/ && NF > 0 {c++} END {print c+0}')"
    if [[ "$snap_count" -eq 0 ]]; then
      check_pass "Nenhum snapshot pendente na VM ${SRC_VMID}."
    else
      check_fail "VM ${SRC_VMID} possui ${snap_count} snapshot(s) pendente(s). Consolide antes de migrar."
    fi

    # ISO montada
    local mounted_isos
    mounted_isos="$(grep 'media=cdrom' <<< "$src_cfg" | grep -v ': none,media=cdrom' || true)"
    if [[ -z "$mounted_isos" ]]; then
      check_pass "Nenhuma ISO montada na VM ${SRC_VMID}."
    else
      check_fail "ISO montada detectada na VM ${SRC_VMID}: ${mounted_isos}"
    fi

    # Status e Guest Agent
    local vm_status
    vm_status="$(qm status "$SRC_VMID" 2>/dev/null | awk '{print $2}')"
    if [[ "$vm_status" == "running" ]]; then
      if qm agent "$SRC_VMID" ping >/dev/null 2>&1; then
        check_pass "VM ${SRC_VMID} está running e QEMU Guest Agent responde ao ping."
      else
        check_fail "VM ${SRC_VMID} está running, mas 'qm agent ${SRC_VMID} ping' falhou (necessário para shutdown limpo)."
      fi
    elif [[ "$vm_status" == "stopped" ]]; then
      check_pass "VM ${SRC_VMID} já está parada (stopped)."
    else
      check_fail "Status inesperado da VM ${SRC_VMID}: '${vm_status}'."
    fi
  else
    check_fail "VM ${SRC_VMID} não encontrada na origem."
  fi

  # 4. Unit systemd não pode estar ativa
  if systemctl is-active --quiet "$UNIT_NAME" 2>/dev/null; then
    check_fail "Serviço '${UNIT_NAME}' já está em execução na origem."
  else
    check_pass "Serviço '${UNIT_NAME}' não está ativo."
  fi

  # 5. Acesso SSH e validações no destino
  local dst_host_out=""
  if dst_host_out="$(remote_ssh "hostname -s" 2>/dev/null)"; then
    if [[ "$dst_host_out" == "${DST_HOSTNAME_PREFIX}"* ]]; then
      check_pass "SSH sem senha para ${DST_USER}@${DST_HOST} validado (hostname: ${dst_host_out})."
    else
      check_fail "SSH conectou em ${DST_HOST}, mas hostname '${dst_host_out}' não começa com '${DST_HOSTNAME_PREFIX}'."
    fi

    # Binários remotos
    local missing_remote
    missing_remote="$(remote_ssh 'for b in qm qmrestore zstd lvs pvesm qemu-system-x86_64; do command -v "$b" >/dev/null 2>&1 || echo "$b"; done' || true)"
    if [[ -z "$missing_remote" ]]; then
      check_pass "Binários remotos presentes em ${DST_HOST} (qm, qmrestore, zstd, lvs, pvesm, qemu-system-x86_64)."
    else
      check_fail "Binários ausentes em ${DST_HOST}: ${missing_remote//$'\n'/ }"
    fi

    # Suporte ao machine type
    if remote_ssh "qemu-system-x86_64 -machine help | grep -qw '${EXPECTED_MACHINE//./\\.}'" 2>/dev/null; then
      check_pass "Machine type '${EXPECTED_MACHINE}' suportado no QEMU de ${DST_HOST}."
    else
      check_fail "Machine type '${EXPECTED_MACHINE}' NÃO suportado em ${DST_HOST}."
    fi

    # Storage local-lvm ativo e com espaço livre >= MIN_FREE_GIB
    local pvesm_line st_status avail_kib avail_gib
    pvesm_line="$(remote_ssh "pvesm status --storage ${DST_STORAGE} 2>/dev/null | awk 'NR==2 {print \$3, \$6}'" || true)"
    st_status="$(awk '{print $1}' <<< "$pvesm_line")"
    avail_kib="$(awk '{print $2}' <<< "$pvesm_line")"
    if [[ "$st_status" == "active" ]] && [[ "$avail_kib" =~ ^[0-9]+$ ]]; then
      avail_gib=$((avail_kib / 1024 / 1024))
      if [[ "$avail_gib" -ge "$MIN_FREE_GIB" ]]; then
        check_pass "Storage '${DST_STORAGE}' ativo em ${DST_HOST} com ${avail_gib} GiB livres (mínimo: ${MIN_FREE_GIB} GiB)."
      else
        check_fail "Storage '${DST_STORAGE}' em ${DST_HOST} tem apenas ${avail_gib} GiB livres (mínimo: ${MIN_FREE_GIB} GiB)."
      fi
    else
      check_fail "Storage '${DST_STORAGE}' indisponível ou inativo em ${DST_HOST} (retorno: '${pvesm_line}')."
    fi

    # VMID 102 livre no destino
    if remote_ssh "qm config ${DST_VMID} >/dev/null 2>&1 || qm status ${DST_VMID} >/dev/null 2>&1"; then
      check_fail "VMID ${DST_VMID} já existe no destino (${DST_HOST}). Libere ou verifique antes de prosseguir."
    else
      check_pass "VMID ${DST_VMID} está livre no destino (${DST_HOST})."
    fi
  else
    check_fail "Falha no acesso SSH sem senha para ${DST_USER}@${DST_HOST}. Checagens remotas ignoradas."
  fi

  echo "=================================================================="
  if [[ "$ERRORS" -gt 0 ]]; then
    log_err "Validação concluída com ${ERRORS} erro(s). Corrija antes de executar 'start'."
    return 1
  fi
  log_ok "Todas as validações passaram com sucesso!"
  return 0
}

# --- Subcomando: start ---
cmd_start() {
  cmd_check

  echo ""
  echo "=================================================================="
  echo " RESUMO DA OPERAÇÃO (DIA 1 — CORTE & STREAM EM BACKGROUND)"
  echo "=================================================================="
  echo " Origem:   ${SRC_HOSTNAME} (${SRC_HOST}) | VM ${SRC_VMID} (${SRC_NAME})"
  echo " Destino:  ${DST_HOST} (${DST_STORAGE}) | VM ${DST_VMID} (${DST_NAME})"
  echo " Ações:    1) Desligamento limpo da VM ${SRC_VMID} (timeout ${SHUTDOWN_TIMEOUT}s)"
  echo "           2) Desativar onboot na VM ${SRC_VMID} (anti split-brain)"
  echo "           3) Stream vzdump | zstd -T${ZSTD_THREADS} -${ZSTD_LEVEL} | ssh -> qmrestore ${DST_VMID}"
  echo " Logs:     ${STATUS_LOG}"
  echo "           ${VZDUMP_LOG}"
  echo "=================================================================="
  confirm_action "MIGRAR"

  local vm_status
  vm_status="$(qm status "$SRC_VMID" | awk '{print $2}')"
  if [[ "$vm_status" == "running" ]]; then
    log_info "Desligando VM ${SRC_VMID} de forma limpa via Guest Agent (timeout ${SHUTDOWN_TIMEOUT}s)..."
    qm shutdown "$SRC_VMID" --timeout "$SHUTDOWN_TIMEOUT"
  fi

  vm_status="$(qm status "$SRC_VMID" | awk '{print $2}')"
  if [[ "$vm_status" != "stopped" ]]; then
    log_err "VM ${SRC_VMID} não atingiu estado 'stopped' (atual: '${vm_status}'). Abortando."
    exit 1
  fi
  log_ok "VM ${SRC_VMID} confirmada em estado 'stopped'."

  log_info "Travando auto-start (onboot=0) na origem para evitar split-brain..."
  qm set "$SRC_VMID" --onboot 0
  log_ok "onboot=0 aplicado na VM ${SRC_VMID}."

  systemctl reset-failed "$UNIT_NAME" 2>/dev/null || true

  log_info "Disparando serviço systemd '${UNIT_NAME}' em background..."
  systemd-run \
    --unit="$UNIT_NAME" \
    --description="Migrar VM ${SRC_VMID} (${SRC_NAME}) para ${DST_HOST} como VM ${DST_VMID} (${DST_NAME})" \
    --setenv="SRC_VMID=${SRC_VMID}" \
    --setenv="DST_USER=${DST_USER}" \
    --setenv="DST_HOST=${DST_HOST}" \
    --setenv="DST_VMID=${DST_VMID}" \
    --setenv="DST_STORAGE=${DST_STORAGE}" \
    --setenv="ZSTD_THREADS=${ZSTD_THREADS}" \
    --setenv="ZSTD_LEVEL=${ZSTD_LEVEL}" \
    --setenv="STATUS_LOG=${STATUS_LOG}" \
    --setenv="VZDUMP_LOG=${VZDUMP_LOG}" \
    /bin/bash -c 'set -uo pipefail
      echo "INICIO: $(date)" > "$STATUS_LOG"
      vzdump "$SRC_VMID" --mode stop --compress 0 --stdout 1 2> "$VZDUMP_LOG" \
        | zstd "-T${ZSTD_THREADS}" "-${ZSTD_LEVEL}" \
        | ssh -o BatchMode=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=6 "${DST_USER}@${DST_HOST}" \
            "set -o pipefail; zstd -d -T${ZSTD_THREADS} | qmrestore - ${DST_VMID} --storage ${DST_STORAGE}" \
            >> "$STATUS_LOG" 2>&1
      RC=$?
      echo "FIM: $(date) | EXIT_CODE: $RC" >> "$STATUS_LOG"
      exit $RC'

  sleep 5
  if ! systemctl is-active --quiet "$UNIT_NAME"; then
    log_err "O serviço '${UNIT_NAME}' encerrou inesperadamente nos primeiros 5 segundos."
    echo "--- ${STATUS_LOG} ---"
    cat "$STATUS_LOG" 2>/dev/null || true
    echo "--- ${VZDUMP_LOG} ---"
    cat "$VZDUMP_LOG" 2>/dev/null || true
    exit 1
  fi

  log_ok "Transferência em andamento no serviço '${UNIT_NAME}'!"
  echo "Acompanhe com:"
  echo "  $0 status"
  echo "  tail -f ${VZDUMP_LOG}"
}

# --- Subcomando: status ---
cmd_status() {
  require_root
  require_source_node

  echo "=================================================================="
  echo " Status da Migração (${UNIT_NAME})"
  echo "=================================================================="

  local unit_state
  unit_state="$(systemctl is-active "$UNIT_NAME" 2>/dev/null || true)"
  echo "[INFO] Estado systemd (${UNIT_NAME}): ${unit_state:-inactive}"
  systemctl status "$UNIT_NAME" --no-pager -n 10 2>/dev/null || true

  echo ""
  echo "--- Log de Status (${STATUS_LOG}) ---"
  if [[ -f "$STATUS_LOG" ]]; then
    cat "$STATUS_LOG"
  else
    echo "(arquivo ainda não criado)"
  fi

  echo ""
  echo "--- Últimas 20 linhas do vzdump (${VZDUMP_LOG}) ---"
  if [[ -f "$VZDUMP_LOG" ]]; then
    tail -n 20 "$VZDUMP_LOG"
  else
    echo "(arquivo ainda não criado)"
  fi

  echo ""
  echo "--- Destino (${DST_HOST}): qm list & lvs pve/data ---"
  if remote_ssh "qm list && echo '' && lvs pve/data" 2>/dev/null; then
    true
  else
    log_warn "Não foi possível consultar o destino ${DST_HOST} via SSH."
  fi
}

# --- Subcomando: finish ---
cmd_finish() {
  require_root
  require_source_node

  echo "=================================================================="
  echo " Finalização Dia 2: VM ${DST_VMID} (${DST_NAME}) em ${DST_HOST}"
  echo "=================================================================="

  if systemctl is-active --quiet "$UNIT_NAME"; then
    log_err "O serviço '${UNIT_NAME}' ainda está ativo. Aguarde a conclusão antes de executar 'finish'."
    exit 1
  fi

  if [[ ! -f "$STATUS_LOG" ]] || ! grep -q "EXIT_CODE: 0" "$STATUS_LOG"; then
    log_err "Log '${STATUS_LOG}' ausente ou não registra 'EXIT_CODE: 0'. Verifique com '$0 status'."
    exit 1
  fi
  log_ok "Conclusão com EXIT_CODE: 0 confirmada em ${STATUS_LOG}."

  # Validação anti split-brain na origem
  local src_status src_onboot
  src_status="$(qm status "$SRC_VMID" | awk '{print $2}')"
  src_onboot="$(qm config "$SRC_VMID" | awk -F': ' '/^onboot:/ {print $2}')"
  if [[ "$src_status" != "stopped" ]] || [[ "$src_onboot" != "0" ]]; then
    log_err "Origem insegura (anti split-brain): VM ${SRC_VMID} status='${src_status}', onboot='${src_onboot}'."
    log_err "Esperado: status='stopped' e onboot='0'."
    exit 1
  fi
  log_ok "Anti split-brain OK na origem: VM ${SRC_VMID} stopped e onboot=0."

  # Validações no destino
  if ! remote_ssh "hostname -s" >/dev/null 2>&1; then
    log_err "Falha de conexão SSH com ${DST_USER}@${DST_HOST}."
    exit 1
  fi

  local dst_status dst_cfg
  dst_status="$(remote_ssh "qm status ${DST_VMID}" 2>/dev/null | awk '{print $2}' || true)"
  if [[ "$dst_status" != "stopped" ]]; then
    log_err "VM ${DST_VMID} no destino deve estar 'stopped' antes dos ajustes (atual: '${dst_status}')."
    exit 1
  fi

  dst_cfg="$(remote_ssh "qm config ${DST_VMID}")"
  grep -q "^efidisk0: ${DST_STORAGE}:" <<< "$dst_cfg" || {
    log_err "efidisk0 em '${DST_STORAGE}' não encontrado em qm config ${DST_VMID}."
    exit 1
  }
  grep -q "$EXPECTED_MAC" <<< "$dst_cfg" || {
    log_err "MAC esperado (${EXPECTED_MAC}) não encontrado em qm config ${DST_VMID}."
    exit 1
  }
  grep -q "$EXPECTED_UUID" <<< "$dst_cfg" || {
    log_err "SMBIOS UUID esperado (${EXPECTED_UUID}) não encontrado em qm config ${DST_VMID}."
    exit 1
  }

  local vol_scsi0 vol_scsi1
  vol_scsi0="$(awk '/^scsi0:/ {print $2}' <<< "$dst_cfg" | cut -d',' -f1)"
  vol_scsi1="$(awk '/^scsi1:/ {print $2}' <<< "$dst_cfg" | cut -d',' -f1)"
  if [[ "$vol_scsi0" != "${DST_STORAGE}:"* ]] || [[ "$vol_scsi1" != "${DST_STORAGE}:"* ]]; then
    log_err "Volumes scsi0/scsi1 inesperados: scsi0='${vol_scsi0}', scsi1='${vol_scsi1}'."
    exit 1
  fi
  log_ok "Configuração restaurada validada em ${DST_HOST} (${vol_scsi0}, ${vol_scsi1})."

  echo ""
  echo "--- Thinpool no destino (${DST_HOST}) ---"
  remote_ssh "lvs pve/data"
  echo ""
  echo "Ajustes que serão aplicados na VM ${DST_VMID} (${DST_HOST}):"
  echo "  1) qm set ${DST_VMID} --name ${DST_NAME} --onboot 1"
  echo "  2) qm set ${DST_VMID} --scsi0 ${vol_scsi0},size=700G,ssd=1,discard=on"
  echo "  3) qm set ${DST_VMID} --scsi1 ${vol_scsi1},size=850G,ssd=1,discard=on"
  echo "  4) qm start ${DST_VMID}"
  echo "=================================================================="
  confirm_action "INICIAR"

  log_info "Aplicando nome, onboot=1 e discard=on no destino..."
  remote_ssh "qm set ${DST_VMID} --name ${DST_NAME} --onboot 1"
  remote_ssh "qm set ${DST_VMID} --scsi0 '${vol_scsi0},size=700G,ssd=1,discard=on'"
  remote_ssh "qm set ${DST_VMID} --scsi1 '${vol_scsi1},size=850G,ssd=1,discard=on'"
  log_ok "Parâmetros aplicados."

  log_info "Iniciando VM ${DST_VMID} (${DST_NAME}) em ${DST_HOST}..."
  remote_ssh "qm start ${DST_VMID}"

  log_info "Aguardando QEMU Guest Agent responder (até 60s)..."
  local attempt
  local agent_ok=0
  for attempt in $(seq 1 12); do
    if remote_ssh "qm agent ${DST_VMID} ping" >/dev/null 2>&1; then
      agent_ok=1
      break
    fi
    sleep 5
  done

  if [[ "$agent_ok" -eq 1 ]]; then
    log_ok "QEMU Guest Agent respondendo na VM ${DST_VMID} (tentativa ${attempt}/12)!"
  else
    log_warn "Guest Agent ainda não respondeu em 60s. Acompanhe o boot pelo Console (noVNC) em ${DST_HOST}."
  fi

  echo ""
  remote_ssh "qm list"
}

# --- Subcomando: rollback ---
cmd_rollback() {
  require_root
  require_source_node

  if ! remote_ssh "hostname -s" >/dev/null 2>&1; then
    log_err "Falha de conexão SSH com ${DST_USER}@${DST_HOST}. Não é seguro religar a origem sem garantir parada do destino."
    exit 1
  fi

  echo "=================================================================="
  echo " ROLLBACK IMEDIATO"
  echo " 1) No destino (${DST_HOST}): parar VM ${DST_VMID} e setar onboot=0"
  echo " 2) Na origem  (${SRC_HOST}): setar onboot=1 e iniciar VM ${SRC_VMID} (${SRC_NAME})"
  echo "=================================================================="
  confirm_action "ROLLBACK"

  if remote_ssh "qm status ${DST_VMID} >/dev/null 2>&1"; then
    local dst_status
    dst_status="$(remote_ssh "qm status ${DST_VMID}" | awk '{print $2}')"
    if [[ "$dst_status" == "running" ]]; then
      log_info "Parando VM ${DST_VMID} no destino (${DST_HOST})..."
      remote_ssh "qm stop ${DST_VMID}"
    fi
    remote_ssh "qm set ${DST_VMID} --onboot 0"
    dst_status="$(remote_ssh "qm status ${DST_VMID}" | awk '{print $2}')"
    if [[ "$dst_status" != "stopped" ]]; then
      log_err "VM ${DST_VMID} no destino ainda não está parada ('${dst_status}'). Abortando subida da origem."
      exit 1
    fi
    log_ok "VM ${DST_VMID} parada e onboot=0 no destino."
  else
    log_info "VM ${DST_VMID} não existe no destino (${DST_HOST}). Prosseguindo com a origem."
  fi

  log_info "Restaurando onboot=1 e iniciando VM ${SRC_VMID} na origem (${SRC_HOST})..."
  qm set "$SRC_VMID" --onboot 1
  qm start "$SRC_VMID"
  log_ok "Rollback concluído: VM ${SRC_VMID} iniciada na origem."
}

# --- Entrypoint ---
main() {
  local subcmd="${1:-}"
  case "$subcmd" in
    check)    cmd_check ;;
    start)    cmd_start ;;
    status)   cmd_status ;;
    finish)   cmd_finish ;;
    rollback) cmd_rollback ;;
    -h|--help|"") usage ;;
    *)
      log_err "Subcomando desconhecido: '${subcmd}'"
      usage
      exit 1
      ;;
  esac
}

main "$@"
