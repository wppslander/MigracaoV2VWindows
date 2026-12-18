# 📋 Playbook Operacional de Migração PVE ➔ PVE (Janela 2 Dias)

> **Guia de Execução Direta (Comandos Nativos Proxmox)**  
> **VM Alvo:** Origem `104` (`rdp`) ➔ Destino `102` (`winsrv-rdp`) | `10.0.0.50` — Windows Server 2016 (UEFI / OVMF / VirtIO SCSI)  
> **Origem:** Proxmox VE `8.1.10` (`10.0.0.10` / `pve-src` / ZFS `Pool2`)  
> **Destino:** Proxmox VE `9.3.1` (`10.0.0.20` / `pve-dest.dominio.local` / `local-lvm`)  
> **Modelo Operacional:** **Dia 1** (1h de janela humana: desligamento + disparo noturno) ➔ **Dia 2** (conferência, boot e homologação)

---

## 📊 Resumo Executivo & Comparativo dos Nós

| Item              | Origem (`10.0.0.10` — `pve-src`)            | Destino (`10.0.0.20` — `pve-dest`)            |
|:----------------- |:------------------------------------------ |:------------------------------------------------------ |
| **Proxmox VE**    | `8.1.10` (kernel `6.5.13-3-pve`)           | `9.3.1` (kernel `7.0.14-32-pve`)                       |
| **Cluster**       | Standalone                                 | Standalone (1 VM: 101 dev-srv em storage-dados) |
| **CPU / RAM**     | Intel Core i7-9700 (8 cores) / 15 GiB      | Intel Xeon Silver 4208 (32 threads, 2 NUMA) / 62 GiB   |
| **Rede**          | `vmbr0` (`eno1`, `10.0.0.10/23`, 1 Gbps) | `vmbr0` (`nic0`, `10.0.0.20/23`, 1 Gbps)             |
| **Storage da VM** | `Pool2` (`zfspool`, ~1,08 TB livres)       | `local-lvm` (`lvmthin`, **2,47 TiB livres**, 0% usado) |

### Inventário da VM `104` (`rdp`) ➔ Destino `102` (`winsrv-rdp`)

- **Compute:** `cores: 4`, `memory: 12288`, `cpu: host`, `bios: ovmf`, `machine: pc-q35-8.1` *(suportada no QEMU do PVE 9.3.1)*, `scsihw: virtio-scsi-pci`, `onboot: 1`.
- **Identidade & Rede:** `net0: virtio=00:0C:29:AA:BB:CC,bridge=vmbr0` | `smbios1: uuid=11111111-2222-3333-4444-555555555555`.
- **Snapshots:** Nenhum (`current`).
- **QEMU Guest Agent:** Ativo e validado (`agent: enabled=1`, `qm agent 104 ping` OK).
- **Discos (`Pool2`):**
  - `efidisk0`: `1M` (`pre-enrolled-keys=0`)
  - `scsi0`: `700G` (`refer: 566G`, `logicalused: 698G`, `ssd=1`) — `C:\` (~77/98 GiB) + `D:\` (~428/502 GiB)
  - `scsi1`: `850G` (`refer: 370G`, `logicalused: 481G`, `ssd=1`) — `F:\` (~481/850 GiB)
  - **Total provisionado:** `1.550 GiB` (~`986 GiB` em uso real NTFS / ~`850–930 GiB` comprimidos no fio).

> [!WARNING]
> **Atenção aos VMIDs entre origem e destino:** Na origem (`10.0.0.10`), o Windows Server é a VM **`104`** (o VMID `102` já pertence à VM `vm-linux`). No destino (`10.0.0.20`), o Windows Server será restaurado como VM **`102`** (`winsrv-rdp`). **Nunca** execute comandos da VM `102` na origem nem da VM `104` no destino.

### Por que PVE ➔ PVE é mais seguro e quase zero-ajuste

Ao contrário da migração VMware ➔ Proxmox, a VM já roda com drivers **VirtIO** nativos, mesma NVRAM UEFI (`efidisk0`), mesma topologia `pc-q35-8.1`, mesmo MAC Address e mesmo SMBIOS UUID. Não há risco de `INACCESSIBLE_BOOT_DEVICE`, placas fantasmas ou reativação forçada de licença.

### Por que `vzdump --stdout | zstd | ssh | zstd -d | qmrestore`

- **Live migration não se aplica:** `cpu: host` com famílias de CPU distintas (`i7-9700` ➔ `Xeon Silver 4208`) e salto de major version (`PVE 8.1` ➔ `PVE 9.3`).
- **Mais seguro e rápido que `qm remote-migrate`:** `remote-migrate` é marcado como `EXPERIMENTAL` no PVE 8.1 e envia `1.550 GiB` brutos (~4h15m em 1 Gbps). O pipeline com `vzdump` + `zstd -T4 -1` envia blocos esparsos comprimidos (**~2h15m–2h40m**), preserva *thin provisioning* no `local-lvm` e mantém a VM original intacta na origem para rollback imediato.

```mermaid
flowchart LR
    SRC["PVE 8.1 (10.0.0.10)\nVM 104 parada em Pool2"] -->|"vzdump --stdout"| Z1["zstd -T4 -1\n(~850-930 GiB no fio)"]
    Z1 -->|"SSH 1 Gbps"| Z2["zstd -d -T4"]
    Z2 -->|"qmrestore - 102"| DST["PVE 9.3 (10.0.0.20)\nVM 102 (winsrv-rdp)\nlocal-lvm (lvmthin)"]
```

---

> [!TIP]
> **Automação disponível:** O script [`migrate_pve_104_to_102.sh`](migrate_pve_104_to_102.sh) (executado no `10.0.0.10` como `root`) encapsula todo o fluxo abaixo com validações de acesso, VMIDs, snapshots, Guest Agent e anti split-brain:
> `./migrate_pve_104_to_102.sh check` ➔ `start` ➔ `status` ➔ `finish` (ou `rollback`).

## ✅ Fase 0 — Pré-Requisitos (Sem Downtime — Status Validado)

Validado em inspeção real nos dois hosts:

- [x] Chave SSH sem senha configurada e testada de `10.0.0.10` ➔ `10.0.0.20` (`pve-dest.dominio.local`).
- [x] Storage `local-lvm` ativo no `10.0.0.20` com `2,47 TiB` livres (`0.00%` usado).
- [x] `VMID 102` livre no `10.0.0.20` (apenas VM `101` `dev-srv` existe em `storage-dados`).
- [x] Sem snapshots pendentes na VM `104` (`current`).
- [x] `pc-q35-8.1` suportada no QEMU do destino e `zstd` instalado em ambos os nós.
- [x] `QEMU Guest Agent` ativo e respondendo na VM `104` (`qm agent 104 ping`).
- [x] ISO `local:iso/virtio-win.iso` ejetada do drive `ide2`.

---

## 🌙 Dia 1 — Corte e Disparo Assistido (~15 min de operação | ~2h15m–2h40m autônomo)

### Passo 1.1 — Desligamento limpo do Windows

1. Avisar os usuários e encerrar sessões RDP ativas no `10.0.0.50`.
2. Desligar o Windows de forma limpa por dentro do SO (`shutdown /s /t 0`) ou via Guest Agent no `10.0.0.10`:
   ```bash
   qm shutdown 104
   ```
   > [!IMPORTANT]
   > **Não** use `qm stop` (desligamento abrupto).

### Passo 1.2 — Confirmar parada, ejetar CD e travar auto-start na origem (`10.0.0.10`)

```bash
qm status 104
# Esperado: status: stopped

# Previne split-brain caso o 10.0.0.10 reinicie durante a noite
qm set 104 --onboot 0
```

### Passo 1.3 — Disparar stream em background via `systemd-run` (`10.0.0.10`)

O `systemd-run` mantém a transferência rodando mesmo se a sessão SSH cair e grava o resultado final em `/var/log/migrate-104-to-102-status.log`:

```bash
systemd-run --unit=migrate-104-to-102 --description="Migrar VM 104 (rdp) para 10.0.0.20 como VM 102 (winsrv-rdp)" \
  /bin/bash -c 'set -uo pipefail; \
    echo "INICIO: $(date)" > /var/log/migrate-104-to-102-status.log; \
    vzdump 104 --mode stop --compress 0 --stdout 1 2> /var/log/migrate-104-to-102-vzdump.log \
      | zstd -T4 -1 \
      | ssh -o BatchMode=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=6 root@10.0.0.20 \
          "set -o pipefail; zstd -d -T4 | qmrestore - 102 --storage local-lvm" \
          >> /var/log/migrate-104-to-102-status.log 2>&1; \
    RC=$?; \
    echo "FIM: $(date) | EXIT_CODE: $RC" >> /var/log/migrate-104-to-102-status.log; \
    exit $RC'
```

### Passo 1.4 — Checklist dos primeiros 5–10 minutos (antes de encerrar o expediente)

Garanta que o pipeline iniciou sem erros:

1. No `10.0.0.10`, verificar serviço ativo:
   ```bash
   systemctl status migrate-104-to-102
   # Esperado: Active: active (running)
   ```
2. Acompanhar progresso inicial do `vzdump`:
   ```bash
   tail -f /var/log/migrate-104-to-102-vzdump.log
   ```
3. Confirmar alocação iniciando no `10.0.0.20`:
   ```bash
   ssh root@10.0.0.20 "qm list && lvs pve/data"
   # Esperado: VM 102 em estado stopped (lock create) e Data% subindo em pve/data
   ```

> [!NOTE]
> Ao concluir durante a madrugada, a VM `102` permanecerá **desligada** no `10.0.0.20` aguardando conferência no Dia 2.

---

## ☀️ Dia 2 — Conferência, Boot e Homologação (~15–20 min)

### Passo 2.1 — Conferir resultado da madrugada (`10.0.0.10`)

```bash
cat /var/log/migrate-104-to-102-status.log
# Esperado: EXIT_CODE: 0

tail -n 30 /var/log/migrate-104-to-102-vzdump.log
# Esperado: "Finished Backup of VM 104" sem erros
```

### Passo 2.2 — Conferir VM e thinpool no destino (`10.0.0.20`)

```bash
qm config 102
lvs pve/data
```

Validar em `qm config 102`:

- `efidisk0`, `scsi0` (`700G`) e `scsi1` (`850G`) todos em `local-lvm` (volumes `vm-102-disk-*`).
- `net0: virtio=00:0C:29:AA:BB:CC,bridge=vmbr0`
- `smbios1: uuid=11111111-2222-3333-4444-555555555555`
- `boot: order=scsi0`, `bios: ovmf`, `machine: pc-q35-8.1`
- `name: rdp` e `onboot: 0` (herdados da origem após o Passo 1.2 — serão ajustados no Passo 2.3).
- Em `lvs pve/data`: `Data%` esperado em ~45–55% e `Meta%` saudável.

### Passo 2.3 — Renomear VM, reativar `onboot` e habilitar `discard=on` (`10.0.0.20`)

Permite que o Windows faça TRIM/reclaim de blocos no thinpool. Use exatamente os nomes de volume exibidos em `qm config 102` (pois o `qmrestore` pode nomear como `vm-102-disk-0`, `disk-1`, `disk-2`):

```bash
qm set 102 --name winsrv-rdp --onboot 1

# Substituir <vol-scsi0> e <vol-scsi1> pelos nomes reais do qm config 102
qm set 102 --scsi0 local-lvm:<vol-scsi0>,size=700G,ssd=1,discard=on
qm set 102 --scsi1 local-lvm:<vol-scsi1>,size=850G,ssd=1,discard=on
```

*(Manter `cores: 4` e `memory: 12288` idênticos na subida inicial.)*

### Passo 2.4 — Dupla verificação anti split-brain e Boot

1. Confirmar na origem (`10.0.0.10`) que a VM continua parada e com `onboot: 0`:
   ```bash
   qm status 104 && qm config 104 | grep onboot
   ```
2. Iniciar a VM no destino (`10.0.0.20`) e acompanhar pelo Console (noVNC):
   ```bash
   qm start 102
   ```

### Passo 2.5 — Checklist de Homologação no Windows (`10.0.0.50`)

- [ ] Confirmar `qm list` no `10.0.0.20` exibindo `102 winsrv-rdp running`.
- [ ] Boot limpo sem BSOD e sem UEFI Interactive Shell.
- [ ] Acesso RDP em `10.0.0.50` funcionando normalmente.
- [ ] Rede, DNS e autenticação AD operacionais.
- [ ] Unidades `C:`, `D:` e `F:` (Marketing) montadas e compartilhamento `\\10.0.0.50\SETOR MARKETING` acessível.
- [ ] Licença do Windows ativa (`slmgr.vbs /xpr` no CMD).
- [ ] Validar `QEMU Guest Agent` respondendo no `10.0.0.20`:
  ```bash
  qm agent 102 ping
  ```

### Registro de Execução Real (17–18/12/2026)

- **Transferência (`17/12/2026 17:10:37` ➔ `19:40:41 -03`):** `EXIT_CODE: 0` | `1.51 TiB` transferidos em `2h 29m 41s` (`176.7 MiB/s` efetivos), com `385.55 GiB` (`24.9%`) de blocos esparsos descartados.
- **Alocação no destino (`pve/data`):** `Data% 46.61%`, `Meta% 2.05%` (`vm-102-disk-0` `4M` EFI, `vm-102-disk-1` `700G` `scsi0`, `vm-102-disk-2` `850G` `scsi1`).
- **Cutover (`18/12/2026` via `./migrate_pve_104_to_102.sh finish`):** `VM 104` validada `stopped` e `onboot=0` na origem; `VM 102` renomeada para `winsrv-rdp` com `onboot=1` e `discard=on`; boot limpo com `QEMU Guest Agent` respondendo na tentativa `3/12` (~15s).

---

## 🔄 Plano de Rollback Imediato (< 2 minutos)

Caso ocorra qualquer falha crítica no Dia 2, a VM original no `10.0.0.10` está intacta:

1. No `10.0.0.20`, garantir VM parada e `onboot` desativado:
   ```bash
   qm stop 102 && qm set 102 --onboot 0
   ```
2. No `10.0.0.10`, restaurar `onboot` e religar:
   ```bash
   qm set 104 --onboot 1 && qm start 104
   ```

---

## 🧹 Pós-Migração (Após 48h–7 dias de estabilidade)

- **Isolamento SSH (anti movimento lateral):** Remover a chave pública do `10.0.0.10` de `/root/.ssh/authorized_keys` no `10.0.0.20` após concluir a migração (e limpar a entrada em `/root/.ssh/known_hosts` no `pve-src` se não houver mais necessidade de acesso).
- **Backups & PBS Off-Host:** Configurar rotina de backup da VM `102` (`winsrv-rdp`) (PBS local em `storage-dados` ou direto no `10.0.0.10` reaproveitado como PBS off-host). Ao usar o `10.0.0.10` como repositório de backup:
  - Preferir **Pull Sync** (o PBS do `pve-src` puxa os snapshots usando um usuário/token `DatastoreReader` do PBS do `pve-dest`), ou enviar via token com permissão restrita `DatastoreBackup` (somente criação, sem `DatastoreAdmin`/exclusão).
  - Aplicar retenção (`Prune`) e `Garbage Collection` no próprio PBS, impedindo que um comprometimento no `pve-dest` apague o histórico de backups no `pve-src`.
- **Descomissionamento na origem:** Somente após janela de carência aprovada, remover a VM `104` (`rdp`) antiga do `10.0.0.10`.

---

## 🛠️ Matriz de Troubleshooting

| Sintoma                                                          | Causa Provável                                    | Ação Corretiva                                                                                                                                                                                                                              |
|:---------------------------------------------------------------- |:------------------------------------------------- |:------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **`EXIT_CODE != 0` em `/var/log/migrate-104-to-102-status.log`** | Queda de rede ou falha de I/O durante a madrugada | Inspecionar `/var/log/migrate-104-to-102-vzdump.log` e `/var/log/migrate-104-to-102-status.log`. **Somente** no `10.0.0.20`, limpar restos parciais (`qm unlock 102 2>/dev/null; qm destroy 102 --purge`). Optar por rollback no `pve-src` ou reexecutar. |
| **`qm agent 102 ping` não responde**                             | Serviço `QEMU-GA` parado no Windows               | Abrir `services.msc` no Windows e iniciar `QEMU Guest Agent` (tipo Automático), ou reinstalar `virtio-win-guest-tools.exe`.                                                                                                                  |
| **Boot cai no UEFI Interactive Shell**                           | Ordem de boot ou `efidisk0` ausente               | Conferir `qm config 102` (`efidisk0` presente e `boot: order=scsi0`).                                                                                                                                                                       |
