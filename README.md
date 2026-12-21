# truenas-home-assistant-os

Skrypt instalujący Home Assistant OS (HAOS) jako maszynę wirtualną na TrueNAS SCALE / Community Edition.

## Wymagania

- TrueNAS SCALE / Community Edition, procesor x86-64 z włączoną wirtualizacją (VT-x / AMD-V)
- 40 GiB wolnego miejsca w puli na dysk 32 GiB; od 8 GiB z dyskiem Sparse (patrz [Dysk](#dysk))
- 2 GiB wolnej pamięci RAM
- dostęp do internetu, serwer DHCP w sieci lokalnej

| Wersja TrueNAS | Stan |
|---|---|
| 25.10 | przetestowana |
| 24.04, 24.10, 25.04, 26 | nietestowana, zgodność API sprawdzona w kodzie źródłowym |

## Użycie

Pobranie skryptu:

```bash
cd /tmp
curl -fLO https://raw.githubusercontent.com/pfranczyk/truenas-home-assistant-os/main/haos-truenas-install.sh
```

Sprawdzenie systemu, bez wprowadzania zmian:

```bash
sudo bash haos-truenas-install.sh
```

Kreator instalacji:

```bash
sudo bash haos-truenas-install.sh -k
```

Instalacja bez pytań:

```bash
sudo bash haos-truenas-install.sh -p tank/vm -i br0 -y
```

Kreator wymaga terminala, dlatego nie działa uruchomiony przez `curl ... | sudo bash`.

## Opcje

| Opcja | Opis | Domyślnie |
|---|---|---|
| `-k` | kreator instalacji | |
| `-y` | instalacja bez pytań, wymaga `-p` i `-i` | |
| `-p ZBIÓR` | pula lub zbiór danych na dysk maszyny | |
| `-i NIC` | karta sieciowa lub mostek | |
| `-n NAZWA` | nazwa maszyny | `haos` |
| `-c LICZBA` | liczba rdzeni | 2 |
| `-m MiB` | pamięć RAM | 2048 |
| `-s GiB` | rozmiar dysku, minimum 32 | 32 |
| `-S` | dysk Sparse, bez rezerwacji miejsca | |
| `-v WERSJA` | wersja HAOS, także beta | najnowsza stabilna |
| `-a` | autostart maszyny razem z TrueNAS | |
| `-N` | bez uruchamiania maszyny po instalacji | |
| `-h` | pomoc | |

Opcje podane razem z `-k` pomijają odpowiednie pytania kreatora.

## Przebieg instalacji

1. Sprawdzenie systemu: uprawnienia, wersja, wirtualizacja, pamięć, miejsce, sieć, dostęp do obrazu.
2. Wybór wersji HAOS, miejsca, karty sieciowej, zasobów, nazwy i autostartu.
3. Pobranie obrazu z [home-assistant/operating-system](https://github.com/home-assistant/operating-system/releases) i weryfikacja sumy SHA-256.
4. Utworzenie zvola i maszyny wirtualnej (UEFI, VirtIO, stały adres MAC).
5. Uruchomienie maszyny i wyświetlenie jej adresu IP.

Po błędzie lub przerwaniu instalacji skrypt usuwa utworzony przez siebie zvol i maszynę.

Przykładowe zakończenie:

```
>>> Ustalam adres IP maszyny
      [ OK ]  Adres IP: 192.168.1.50
>>> Czekam na panel Home Assistanta
      [ OK ]  Panel działa i czeka na założenie konta

=== Gotowe ===

  Otwórz w przeglądarce:  http://192.168.1.50:8123
```

## Dysk

Skrypt tworzy zwykły dysk, który od razu rezerwuje całe miejsce w puli. Dysk może zająć najwyżej 80% wolnego miejsca.

Jeśli miejsca jest za mało, kreator wyświetla ostrzeżenie i po potwierdzeniu tworzy dysk Sparse, który zajmuje tylko tyle, ile zapisano. Trzeba wtedy pilnować wolnego miejsca w puli: gdy się skończy, maszyna może przestać działać i stracić dane.

Przy instalacji bez pytań (`-y`) brak miejsca przerywa instalację, chyba że podano `-S`.

## Sieć

Maszynę można podłączyć do mostka (`br0`) albo bezpośrednio do karty sieciowej.

Przy podłączeniu bezpośrednim Home Assistant i TrueNAS zwykle nie mają ze sobą połączenia, np. udziały SMB z tego samego serwera są niedostępne. Skrypt podaje wtedy adres IP, ale nie sprawdza, czy panel już działa. Komunikacja z pozostałymi urządzeniami w sieci działa w obu przypadkach.

Mostek należy utworzyć przed instalacją w ustawieniach sieci TrueNAS.

## Rozwiązywanie problemów

| Problem | Rozwiązanie |
|---|---|
| Panel się nie otwiera | Pierwszy start trwa od kilku do kilkunastu minut. Stan systemu: `http://ADRES_IP:4357` |
| Nieznany adres IP | Serial Shell maszyny, login `root` bez hasła, polecenie `ha network info` |
| `Cannot guarantee memory` przy starcie | Za mało wolnej pamięci. Zmniejszyć RAM maszyny lub zatrzymać inną |
| Za mało miejsca w `/tmp` | `sudo TMPDIR=/mnt/PULA/KATALOG bash haos-truenas-install.sh -k` |
| `homeassistant.local` otwiera inną instalację | W sieci jest kilka instancji Home Assistanta. Użyć adresu IP |

## Aktualizacja i usuwanie

HAOS i Home Assistanta aktualizuje się w panelu Home Assistanta.

Aby odinstalować, należy usunąć maszynę w TrueNAS razem z jej zvolem. Operacja kasuje wszystkie dane Home Assistanta.

## Licencja

[MIT](LICENSE)

Projekt nieoficjalny, niepowiązany z Home Assistant ani TrueNAS.
