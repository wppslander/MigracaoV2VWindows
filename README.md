# 🚀 Projeto de Migração V2V & PVE ➔ PVE: Windows Server RDP

> **Servidor Alvo:** Windows Server 2016 (64-bit) | 4 vCPUs | 12 GB RAM | 700 GB OS/Dados + 850 GB Marketing | UEFI (OVMF)  
> **Fase 1 (V2V Heterogênea):** VMware ESXi 7.0 (`10.0.0.20`) ➔ Proxmox VE 8.1.10 (`10.0.0.10` / `pve-src` / ZFS `Pool2`) — VM `104` (`rdp`)  
> **Fase 2 (PVE ➔ PVE Homogênea):** Proxmox VE 8.1.10 (`10.0.0.10`) ➔ Proxmox VE 9.3.1 (`10.0.0.20` / `pve-dest` / `local-lvm`) — VM `102` (`winsrv-rdp`)  
> **Status:** 🟢 **Fases 1 e 2 Executadas com Sucesso (Em Homologação Final Pós-Corte)**

---

## 📌 Visão Geral do Projeto

Este repositório reúne toda a documentação de engenharia, playbooks de execução passo a passo, relatos de caso e scripts de automação utilizados na jornada completa de migração de um servidor corporativo crítico Windows Server (Remote Desktop Services / RDP):

1. **Fase 1 (VMware ESXi ➔ Proxmox VE):** Migração heterogênea (**V2V**) do ambiente legado VMware ESXi para Proxmox VE 8.1.10 com armazenamento ZFS (`Pool2`).
2. **Fase 2 (Proxmox VE 8.1 ➔ Proxmox VE 9.3):** Movimentação homogênea (**PVE ➔ PVE**) para o novo host (`10.0.0.20`) com armazenamento `local-lvm` (LVM-thin), executada em janela controlada de 2 dias.

Ambas as fases foram executadas com **zero perda de dados**, **zero tela azul (BSOD)**, preservação de identidade de rede (MAC Address `00:0C:29:AA:BB:CC` e IP `10.0.0.50`) e integridade de licenciamento.

---

## 🏗️ Arquitetura da Solução & Pipeline de Dados

```mermaid
flowchart LR
    subgraph ESXi ["VMware ESXi 7.0 (10.0.0.20)"]
        VM_SRC["VM rdp (Windows Server 2016)\n4 vCPUs | 12GB RAM | 700GB OS\nMAC: 00:0C:29:AA:BB:CC"]
    end

    subgraph Transport ["Pipeline SSH de Baixo Nível"]
        PIPE["cat rdp-flat.vmdk | dd\n(106 MB/s Sustentados - 100% Gigabit)"]
    end

    subgraph Proxmox ["Proxmox VE 8.1 (10.0.0.10)"]
        VM104["VMID 104 (rdp)\nUEFI / OVMF / Machine q35\nRede VirtIO Preservada"]
        ZFS_OS["ZFS Pool2 (700GB OS)\n/dev/zvol/Pool2/vm-104-disk-1\n(Convertido para scsi0 + ssd=1)"]
        ZFS_DATA["ZFS Pool2 (800GB Marketing)\nscsi1 (Volume NTFS Dedicado)"]
    end

    VM_SRC -->|1. Desligamento Limpo| PIPE
    PIPE -->|2. Streaming Direto em Bloco| ZFS_OS
    ZFS_OS -->|3. Boot Seguro SATA -> SCSI| VM104
    ZFS_DATA -->|4. Restauração CIFS/rsync| VM104
```

---

## 💡 Principais Desafios de Engenharia Superados

| Desafio Encontrado | Causa Raiz | Solução Aplicada |
| :--- | :--- | :--- |
| **Timeout de I/O em arquivos >500GB** | API HTTP/FUSE do Proxmox estoura tempo limite em imagens grandes. | Pipeline assíncrono via SSH direto (`cat` + `dd`), atingindo **106 MB/s** e transferindo 751 GB em 1h58m. |
| **Driver VirtIO Recusado (`Code 31`)** | Falta da cadeia de certificados raiz da Red Hat no Windows Server 2016. | Execução do instalador oficial **`virtio-win-guest-tools.exe`**, que registra automaticamente a CA raiz. |
| **Tela Azul (`INACCESSIBLE_BOOT_DEVICE`)** | Driver VirtIO SCSI instalado com `Start = 3` (Demand) não sobe no boot. | **Boot Seguro em 2 Etapas:** Primeiro boot em `sata0` nativo, promoção via `sc config vioscsi start= boot` e virada para `scsi0` (`ssd=1`). |
| **Loop no UEFI Interactive Shell v2.2** | NVRAM (`efidisk0`) reteve ponteiros PCI antigos da topologia VMware. | Reset do disco EFI (`pre-enrolled-keys=0`) e apontamento fallback `FS0:\EFI\Boot\bootx64.efi`. |
| **Conflito de IP e Hardware Fantasma** | Adaptador de rede antigo VMware esmaecido retendo o IP corporativo. | Exibição de dispositivos ocultos (`devmgr_show_nonpresent_devices=1`), remoção da placa antiga e preservação do MAC Address na VirtIO. |
| **Volume Gigante de Dados Secundários** | Volume de Marketing de 800 GiB no disco do sistema gerava gargalos. | Desacoplamento para disco secundário (`scsi1`) e sincronização/restauração automatizada via CIFS/rsync. |

---

## ⚖️ Diferença na Prática: VMware ➔ Proxmox vs. Proxmox ➔ Proxmox

| Aspecto | Fase 1: VMware ESXi ➔ Proxmox VE (Heterogênea) | Fase 2: Proxmox VE ➔ Proxmox VE (Homogênea) |
| :--- | :--- | :--- |
| **Escopo / Storage** | ESXi VMFS (`10.0.0.20`) ➔ PVE 8.1 ZFS `Pool2` (`10.0.0.10`) | PVE 8.1 ZFS `Pool2` (`10.0.0.10`) ➔ PVE 9.3 `local-lvm` LVM-thin (`10.0.0.20`) |
| **Transporte & Desempenho** | `cat *-flat.vmdk \| dd` raw (`106 MB/s`, `751 GB` em `1h58m`) + `CIFS/rsync` separado para `800 GiB` | `vzdump --stdout \| zstd -T4 -1 \| ssh \| zstd -d \| qmrestore` (`1,51 TiB` em `2h 29m 41s`, `176.7 MiB/s` efetivos, `385.55 GiB` / `24.9%` esparsos descartados) |
| **Drivers & Boot** | Injeção de `virtio-win-guest-tools.exe` (CA Red Hat / `Code 31`), boot em 2 etapas (`sata0` ➔ `scsi0`) para evitar `INACCESSIBLE_BOOT_DEVICE`, reset NVRAM UEFI | Quase zero-ajuste: VirtIO, `efidisk0`, `pc-q35-8.1`, MAC `00:0C:29:AA:BB:CC` e SMBIOS UUID preservados; boot direto com `QEMU Guest Agent` respondendo em ~15s |
| **Rede & Licenciamento** | Limpeza de adaptadores VMware fantasmas + reativação Retail (`slmgr.vbs /ato`) | Preservação transparente de interface, MAC e identidade de hardware |
| **Thin Provisioning & TRIM** | Criação manual de ZVOL + volume NTFS separado | Thin provisioning preservado no `local-lvm` (`Data% 46.61%`, `Meta% 2.05%`) com `discard=on` |
| **Automação & Rollback** | Procedimento manual em múltiplas etapas | Script idempotente em janela de 2 dias ([migrate_pve_104_to_102.sh](migrate_pve_104_to_102.sh)), `systemd-run`, trava anti split-brain (`onboot=0`) e rollback frio em `< 2 min` |

---

## 📂 Estrutura do Repositório

```text
.
├── README.md                      # Visão geral, arquitetura e introdução
├── PLAYBOOK_MIGRACAO_V2V.md       # Manual operacional completo VMware ➔ PVE (Fase 0 a 8 + Troubleshooting)
├── PLAYBOOK_MIGRACAO_PVE_TO_PVE.md # Playbook operacional PVE (10.0.0.10) ➔ PVE (10.0.0.20 / local-lvm) em 2 dias
├── migrate_pve_104_to_102.sh      # Orquestrador PVE ➔ PVE (check, start, status, finish, rollback)
├── sync_marketing.sh              # Script de sincronização prévia de segurança (CIFS + rsync)
├── restore_marketing.sh           # Script de restauração de dados para nova unidade (CIFS + rsync)
├── credentials.env.example        # Exemplo seguro de arquivo de credenciais
├── .agents/                       # Contexto e regras dos agentes inteligentes
└── antigo/                        # Arquivos históricos, rascunhos e legados (ignorado no git)
```


---

## 🛠️ Scripts Operacionais

### 1. `sync_marketing.sh`
Realiza a sincronização incremental prévia a quente dos dados compartilhados da rede (`//10.0.0.50/SETOR MARKETING`) diretamente para o pool ZFS do Proxmox (`/Pool2/marketing_backup`), reduzindo o tempo de corte final.
```bash
# Executado no Proxmox VE
./sync_marketing.sh
```

### 2. `restore_marketing.sh`
Restaura os dados do pool ZFS para a nova unidade formatada em NTFS (`scsi1`) vinculada à VM já em produção no Proxmox.
```bash
# Executado no Proxmox VE
./restore_marketing.sh
```

### 3. `migrate_pve_104_to_102.sh`
Orquestra a migração **PVE ➔ PVE** em janela de 2 dias (`10.0.0.10` VM `104` ➔ `10.0.0.20` VM `102`) via `systemd-run`, mantendo trava anti split-brain e validação pós-corte.
```bash
# Executado no nó de origem (10.0.0.10) como root
./migrate_pve_104_to_102.sh check     # Valida pré-requisitos (somente leitura)
./migrate_pve_104_to_102.sh start     # Desliga VM 104, trava onboot=0 e inicia stream
./migrate_pve_104_to_102.sh status    # Consulta serviço systemd, logs e thinpool no destino
./migrate_pve_104_to_102.sh finish    # Renomeia para winsrv-rdp, ativa discard=on e sobe VM 102
./migrate_pve_104_to_102.sh rollback  # Contingência: para VM 102 e religa VM 104 na origem
```

---

## 🔮 Pós-Migração & Próximos Passos

Com a execução concluída da movimentação **Proxmox para Proxmox** (`10.0.0.10` PVE 8.1.10 ➔ `10.0.0.20` PVE 9.3.1 em `local-lvm`, registrada em [PLAYBOOK_MIGRACAO_PVE_TO_PVE.md](PLAYBOOK_MIGRACAO_PVE_TO_PVE.md)), restam apenas as ações pós-corte:

1. **Homologação final em produção (RDP):** Validar acesso de usuários em `10.0.0.50`, AD/DNS, unidades `C:`, `D:`, `F:`, compartilhamento `\\10.0.0.50\SETOR MARKETING` e ativação do Windows.
2. **Janela de carência (48h–7 dias):** Manter a `VM 104` (`rdp`) parada e com `onboot=0` no `10.0.0.10` como rollback frio imediato (`< 2 min`).
3. **Backup off-host (PBS):** Configurar rotina de backup da `VM 102` (`winsrv-rdp`), utilizando o `10.0.0.10` via Pull Sync ou token restrito `DatastoreBackup`.
4. **Hardening & Descomissionamento:** Remover a chave SSH do `10.0.0.10` em `/root/.ssh/authorized_keys` do `10.0.0.20` e, após aprovação da janela de carência, descomissionar a `VM 104` antiga.

---
*Documentação consolidada pela equipe de Engenharia e Infraestrutura.*
