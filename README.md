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

Stáhněte `PodobneFotky-X.Y.zip` z [Releases](../../releases/latest), rozbalte a přesuňte **Podobné fotky.app** do složky Aplikace.

Aplikace není podepsaná certifikátem Apple. Při prvním spuštění na ni proto klikněte pravým tlačítkem a zvolte **Otevřít**, nebo v Terminálu spusťte:

```bash
xattr -dr com.apple.quarantine "/Applications/Podobné fotky.app"
```

## Sestavení ze zdrojů

Potřebujete Xcode Command Line Tools (`xcode-select --install`):

```bash
./build.sh
```

## Vydání nové verze

1. Zvyšte číslo v souboru `VERSION` (např. `1.0` → `1.1`).
2. Spusťte `./release.sh "Co je nového"`.

Skript aplikaci sestaví, zabalí, nahraje změny na GitHub a vytvoří vydání. Nainstalované aplikace si novou verzi najdou při dalším spuštění.
