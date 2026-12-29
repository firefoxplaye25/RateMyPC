# RateMyPC

Script em PowerShell para avaliar e dar nota (**0 a 100**) ao desempenho de cada peca do PC — sem precisar de Admin, internet (apos baixar) ou instalar programas.

## Como executar

Cole no PowerShell e pressione **Enter**:

```powershell
irm https://abre.ai/scorepc | iex
```

Ou usando o link direto do GitHub:

```powershell
irm https://raw.githubusercontent.com/firefoxplaye25/RateMyPC/main/ScoreMyPC.ps1 | iex
```

*(Compativel com Windows 10/11, PowerShell 5.1 e PowerShell 7+.)*

## O que e avaliado

| Peca | Peso | Como e medido |
| :--- | :---: | :--- |
| **CPU** | 30% | Benchmark real Single-Thread e Multi-Thread (`BigInteger.ModPow`) |
| **GPU** | 30% | Estimativa por modelo + VRAM real de 64 bits via Registro |
| **RAM** | 20% | Benchmark real de copia em memoria + capacidade + velocidade/DDR |
| **Armazenamento** | 15% | Escrita sequencial real (`WriteThrough`) + tipo/barramento (`NVMe`/`SSD`/`HDD`) |
| **Rede** | 5% | Capacidade do link fisico ativo |

## Executar localmente com opcoes

```powershell
powershell -ExecutionPolicy Bypass -File .\ScoreMyPC.ps1 -ExportJson
```

Parametros opcionais:
- `-ExportJson`: salva o relatorio completo em `.json`
- `-NoColor`: desativa cores no terminal
- `-NoPause`: fecha sem esperar `Enter` ao final
