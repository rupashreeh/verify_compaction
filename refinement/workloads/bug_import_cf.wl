# bug_import_cf.wl: a failed column family import leaves the family behind.
set style level
put k1
fail options_write   # writing the OPTIONS file during the import fails
import_cf k2         # export a family holding k2, import it as "imp": returns an error
