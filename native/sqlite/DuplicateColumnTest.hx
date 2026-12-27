import sys.db.Connection;
import sys.db.Sqlite;

/**
 * A query with the same column name twice is refused. The refused result must release its statement once: the garbage
 * collector used to release it a second time, which could crash or damage whatever had taken over that memory.
 * Run with a build of sqlite.hdll next to the .hl file:
 *   haxe -cp native/sqlite -main DuplicateColumnTest -hl dup.hl && hl dup.hl
 */
class DuplicateColumnTest {
    static inline var ROUNDS = 3000;

    static function main() {
        var file = "duplicate-column-test.db";
        if (sys.FileSystem.exists(file)) sys.FileSystem.deleteFile(file);
        var conn = Sqlite.open(file);
        conn.request("CREATE TABLE t (id INTEGER, name TEXT)");
        conn.request("INSERT INTO t VALUES (1, 'one'), (2, 'two'), (3, 'three')");
        for (round in 0...ROUNDS) {
            // A result that is still being read must survive the refused query.
            var open = conn.request("SELECT id, name FROM t ORDER BY id");
            check(open.next().id == 1, "first row");
            refuse(conn);
            check(open.next().name == "two", "second row after a refused query");
            if (round % 10 == 0) hl.Gc.major();
        }
        hl.Gc.major();
        check(conn.request("SELECT count(*) AS n FROM t").next().n == 3, "the connection still works");
        conn.close();
        // Every statement was released, so the database can be deleted and opened again.
        sys.FileSystem.deleteFile(file);
        Sys.println("OK: " + ROUNDS + " refused queries");
    }

    static function refuse(conn:Connection):Void {
        var message:String = null;
        try conn.request("SELECT id, id FROM t") catch (e:Dynamic) message = Std.string(e);
        check(message != null && message.indexOf("Same field is two times") >= 0, "refused, got: " + message);
    }

    static function check(ok:Bool, what:String):Void {
        if (!ok) {
            Sys.println("FAILED: " + what);
            Sys.exit(1);
        }
    }
}
