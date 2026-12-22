# Podobné fotky

Aplikace pro macOS, která ve složce najde skupiny podobných fotek. V každé skupině vyberete, které fotky ponechat, a ostatní se označí ke smazání nebo rovnou přesunou do Koše.

- Porovnává buď celou fotku, nebo jen hlavní motiv (pozadí nehraje roli).
- Citlivost 0–100 % (100 % = jen téměř stejné fotky).
- Skupiny jsou seřazené od největší.
- Předvybere nejostřejší fotku s nejvyšším rozlišením.
- Neomezené Zpět (⌘Z) včetně vrácení souborů z Koše.
- Po spuštění zkontroluje, jestli je na GitHubu novější verze, a umí se sama aktualizovat.

Požadavky: macOS 13 nebo novější.

## Instalace

V Terminálu spusťte:

```bash
curl -fsSL https://raw.githubusercontent.com/Luboshort/PodobneFotky/main/install.sh | bash
```

Skript stáhne poslední verzi, nainstaluje ji do složky Aplikace a spustí. Stejným příkazem jde aplikaci kdykoli přeinstalovat. Další aktualizace pak aplikace nabídne sama po spuštění.

Ruční instalace: stáhněte `PodobneFotky.zip` z [Releases](../../releases/latest), rozbalte a přesuňte **Podobné fotky.app** do Aplikací. Aplikace není podepsaná certifikátem Apple, proto ji poprvé otevřete pravým tlačítkem → **Otevřít**.

## Sestavení ze zdrojů

Potřebujete Xcode Command Line Tools (`xcode-select --install`):

```bash
./build.sh
```

## Vydání nové verze

1. Zvyšte číslo v souboru `VERSION` (např. `1.0` → `1.1`).
2. Spusťte `./release.sh "Co je nového"`.

Skript aplikaci sestaví, zabalí, nahraje změny na GitHub a vytvoří vydání. Nainstalované aplikace si novou verzi najdou při dalším spuštění.

## Ikona

Ikona aplikace je v souboru `AppIcon.png` (1024 × 1024 px). Ve složce `ikony/` jsou další varianty. Pro výměnu stačí zkopírovat jinou variantu přes `AppIcon.png` a znovu spustit `./build.sh`.
