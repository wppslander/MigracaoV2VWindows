# AGENTS.md - Contexto & Estado Atual da Migração V2V

## 📌 Visão Geral do Projeto
Migração operacional de servidor Windows RDP do ambiente **VMware ESXi** para **Proxmox VE**.

* **VM Alvo:** `rdp` (`10.0.0.50` / `rdp.dominio.local`) - Windows Server 2016 (64-bit), 4 vCPUs, 12 GB RAM, UEFI.

* **Proxmox VE (Destino):** `10.0.0.10` (User: `root`, Hostname: `pve-src`, PVE 8.1.10)
* **VMware ESXi (Origem):** `10.0.0.20` (User: `root`, ESXi 7.0.0)
* **MAC Address Oficial da Origem:** `00:0C:29:AA:BB:CC`

---

## 🚦 Status Atual (Última atualização: 18/12/2026) - 🟢 Fases 1 e 2 Executadas
* [x] **Fase 1 — V2V VMware ➔ Proxmox (`10.0.0.20` ESXi ➔ `10.0.0.10` `pve-src`):** VM `104` (`rdp`) migrada com sucesso (ZFS `Pool2`, VirtIO SCSI, `virtio-win-guest-tools.exe`, MAC `00:0C:29:AA:BB:CC`, licença ativa, Marketing `scsi1` restaurado).
* [x] **Fase 2 — PVE ➔ PVE (`10.0.0.10` ➔ `10.0.0.20` `pve-dest` / `local-lvm`):** Executada em 17–18/12/2026 via `migrate_pve_104_to_102.sh` (`EXIT_CODE: 0`, `1.51 TiB` em `2h 29m 41s` a `176.7 MiB/s`, `Data% 46.61%`, `VM 102 winsrv-rdp running`, Guest Agent OK na tentativa `3/12`).

---

## 📄 Arquivos de Referência do Projeto
* `README.md`: Visão executiva, arquitetura, scripts e guia rápido do repositório.
* `PLAYBOOK_MIGRACAO_V2V.md`: Playbook operacional consolidado passo a passo com troubleshooting, pronto para replicação (VMware ➔ Proxmox).
* `PLAYBOOK_MIGRACAO_PVE_TO_PVE.md`: Playbook operacional da migração PVE `10.0.0.10` (`Pool2`) ➔ PVE `10.0.0.20` (`local-lvm`) em janela de 2 dias.
* `migrate_pve_104_to_102.sh`: Script orquestrador PVE ➔ PVE (`check`, `start`, `status`, `finish`, `rollback`).
* `sync_marketing.sh`: Script operacional de montagem CIFS e rsync incremental do marketing.
* `restore_marketing.sh`: Script operacional de restauração dos dados para o novo volume do Windows.
* `credentials.env.example`: Modelo de variáveis/credenciais.
* `antigo/`: Diretório contendo documentação histórica, relatos de caso e legados (ignorado pelo git).

---

## ☀️ Pendências Pós-Migração (`10.0.0.20` / VM `102`)
1. **[ ] Homologação final em produção:** Confirmar RDP em `10.0.0.50`, AD/DNS, unidades `C:`, `D:`, `F:`, compartilhamento `\\10.0.0.50\SETOR MARKETING` e `slmgr.vbs /xpr`.
2. **[ ] Janela de carência (48h–7 dias):** Manter VM `104` parada com `onboot=0` no `10.0.0.10` para rollback frio imediato.
3. **[ ] Backup off-host (PBS):** Configurar backup da VM `102` (`winsrv-rdp`) usando `10.0.0.10` via Pull Sync ou token `DatastoreBackup`.
4. **[ ] Hardening & Descomissionamento:** Remover chave SSH do `pve-src` de `/root/.ssh/authorized_keys` no `pve-dest` e descomissionar a VM `104` antiga após aprovação.

