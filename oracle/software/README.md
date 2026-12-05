# Oracle-Installationsmedien

Hier muessen vor `vagrant up` die beiden Archive von
<https://www.oracle.com/database/technologies/oracle26ai-linux-downloads.html> liegen
(Oracle-Konto und Lizenzbestaetigung noetig, deshalb nicht automatisierbar):

| Datei | Inhalt |
|---|---|
| `LINUX.X64_2326100_grid_home.zip` | Grid Infrastructure 26ai |
| `LINUX.X64_2326100_db_home.zip`   | Oracle AI Database 26ai |

Heissen die Dateien bei einem neueren Release anders, die Namen in
`config/lab.yml` unter `oracle.software` anpassen. Die Archive werden von Git
ignoriert.
