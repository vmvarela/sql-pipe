# Regenerate the README demo with VHS (https://github.com/charmbracelet/vhs):
#   cd docs/demo && vhs ../demo.tape
# Requires sql-pipe, ttyd and ffmpeg on PATH.
Output ../demo.gif

Require sql-pipe

Set Shell "bash"
Set FontSize 20
Set Width 1200
Set Height 600
Set Padding 24
Set Theme "Catppuccin Mocha"
Set TypingSpeed 45ms
Set Framerate 24

Hide
Type "export PS1='$ ' && clear"
Enter
Sleep 500ms
Show

Type "sql-pipe orders.csv customers.csv 'SELECT c.name, SUM(o.amount) AS total"
Enter
Type "  FROM orders o JOIN customers c ON o.cust_id = c.id"
Enter
Type "  GROUP BY c.name ORDER BY total DESC'"
Enter
Sleep 3s

Type `sql-pipe -I ndjson logs.ndjson "SELECT service, COUNT(*) AS errors`
Enter
Type `  FROM logs WHERE level='error' GROUP BY service ORDER BY errors DESC"`
Enter
Sleep 3s

Type "sql-pipe --inspect stats orders.csv"
Enter
Sleep 3.5s
