import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'platform/db_platform.dart' as platform;

/// Handles opening the pre-populated SQLite database bundled as an asset.
///
/// This file is deliberately platform-agnostic: it never imports dart:io
/// or any web-only package directly. The only two things that genuinely
/// need different code per platform — which SQLite engine to use, and
/// what a "database path" even means — live behind platform/db_platform.dart,
/// which picks the right implementation at COMPILE time so the web build
/// never has to resolve a dart:io import at all. Everything else here goes
/// through the universal `databaseFactory`/`Database` API, which works
/// identically on mobile, desktop, and web once the right engine is set.
///
/// IMPORTANT: the local copy on a device/browser is only ever written
/// once, the first time the app runs — after that, we just open whatever
/// already exists. If the bundled asset DB is later updated (new content,
/// fixed search index...), a device that already installed an earlier
/// build would silently keep using its old, stale local copy forever
/// without the version check below. [_currentContentVersion] fixes this:
/// bump it whenever assets/db/app_data.db changes in a way that needs to
/// reach already-installed devices.
class DbHelper {
  /// The in-flight (or finished) initialisation, shared by every caller.
  ///
  /// IMPORTANT: this MUST be memoised as a Future, not just as the resulting
  /// Database. AppShell builds every tab at cold start (IndexedStack), so
  /// Home, Bible, Hymns, Dictionary... all ask for the database within the
  /// same few milliseconds. When only the finished Database was cached,
  /// each of them started its OWN [_initDb]: on a fresh install that meant
  /// several simultaneous copies of the 20 MB asset onto the same file, and
  /// on an upgrade several simultaneous content refreshes (ATTACH of the
  /// same alias, overlapping transactions). One of those callers would then
  /// fail — silently, e.g. leaving the "Verset du jour" card empty.
  static Future<Database>? _dbFuture;
  static const _dbFileName = 'app_data.db';

  static bool _fts5Available = true;

  /// Whether this device's SQLite was built with the FTS5 module.
  ///
  /// Android uses the phone's OWN system SQLite through sqflite, and not
  /// every Android build includes FTS5. Without it, anything touching an
  /// FTS table fails with "no such module: fts5" — including a plain
  /// INSERT into bible_verses/hymns/dictionary_entries, because the
  /// bundled database has AFTER INSERT triggers that feed the FTS tables.
  /// That made the content refresh (and therefore the whole database)
  /// fail on such devices. Everything FTS-related is now conditional on
  /// this flag, and the searches fall back to LIKE (see the repositories).
  static bool get fts5Available => _fts5Available;

  static Future<bool> _probeFts5(Database db) async {
    try {
      await db.execute('CREATE VIRTUAL TABLE temp.emu_fts5_probe USING fts5(x)');
      await db.execute('DROP TABLE temp.emu_fts5_probe');
      return true;
    } catch (_) {
      return false;
    }
  }

  static const _ftsTriggers = ['bible_verses_ai', 'hymns_ai', 'dictionary_ai'];

  /// Bump this whenever assets/db/app_data.db is regenerated with new or
  /// fixed content/schema that already-installed devices need to receive.
  static const int _currentContentVersion = 10;
  static const _kLastAppliedVersionPref = 'db.lastAppliedContentVersion';

  static bool _factoryInitialized = false;

  /// Choisit le moteur SQLite de la plateforme, une seule fois. Utile à ceux
  /// qui ouvrent leur propre fichier de base (par exemple les notes).
  static Future<void> ensureFactory() async {
    if (_factoryInitialized) return;
    await platform.initializeDatabaseFactory();
    _factoryInitialized = true;
  }

  static Future<Database> get database {
    return _dbFuture ??= _initDb().catchError((Object e, StackTrace s) {
      // Don't cache a failure forever: let the next caller try again.
      _dbFuture = null;
      // ignore: avoid_print
      print('EMU_DB_ERROR: $e\n$s');
      Error.throwWithStackTrace(e, s);
    });
  }

  static Future<Database> _initDb() async {
    if (!_factoryInitialized) {
      await platform.initializeDatabaseFactory();
      _factoryInitialized = true;
    }

    final dbPath = await platform.getDatabasePath(_dbFileName);
    final exists = await databaseFactory.databaseExists(dbPath);

    if (!exists) {
      final bytes = await _loadAssetBytes();
      await databaseFactory.writeDatabaseBytes(dbPath, bytes);
      await _setLastAppliedVersion(_currentContentVersion);
      final fresh = await databaseFactory.openDatabase(dbPath);
      _fts5Available = await _probeFts5(fresh);
      return fresh;
    }

    // A local DB already exists (previous install, or an earlier build).
    // Check whether it's up to date with THIS build's content, and
    // refresh it if not.
    var db = await databaseFactory.openDatabase(dbPath);
    _fts5Available = await _probeFts5(db);
    final lastApplied = await _getLastAppliedVersion();
    if (lastApplied < _currentContentVersion) {
      if (kIsWeb) {
        // On the web, bookmarks/notes/highlights never live in this
        // local database (they go to Supabase instead — see Phase 2/3),
        // so there is no personal data to protect here: a full wipe and
        // reseed is simple, safe, and always converges to a correct,
        // fully up-to-date schema.
        await db.close();
        final bytes = await _loadAssetBytes();
        await databaseFactory.writeDatabaseBytes(dbPath, bytes);
        db = await databaseFactory.openDatabase(dbPath);
      } else {
        // Mobile/desktop: bookmarks/notes/highlights DO live in this same
        // file, so refresh content tables + search indexes surgically,
        // preserving personal data untouched.
        await _ensureSchema(db);
        await _refreshContentFromAsset(db);
      }
      await _setLastAppliedVersion(_currentContentVersion);
    }
    return db;
  }

  static Future<Uint8List> _loadAssetBytes() async {
    final data = await rootBundle.load('assets/db/$_dbFileName');
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  static Future<int> _getLastAppliedVersion() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_kLastAppliedVersionPref) ?? 0;
  }

  static Future<void> _setLastAppliedVersion(int version) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kLastAppliedVersionPref, version);
  }

  /// Recreates any table/column/FTS setup that might be missing from an
  /// older local DB (e.g. a device that installed a build from before
  /// 'notes'/'highlights' existed), so a version bump always converges to
  /// the same schema regardless of how old the local copy is.
  /// (Mobile/desktop only — see the web branch in [_initDb].)
  static Future<void> _ensureSchema(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS notes (
        id INTEGER PRIMARY KEY,
        type TEXT NOT NULL,
        ref_id INTEGER NOT NULL,
        note_text TEXT NOT NULL,
        created_at TEXT DEFAULT CURRENT_TIMESTAMP,
        updated_at TEXT DEFAULT CURRENT_TIMESTAMP
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_notes_ref ON notes(type, ref_id)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS highlights (
        id INTEGER PRIMARY KEY,
        type TEXT NOT NULL,
        ref_id INTEGER NOT NULL,
        color_hex TEXT NOT NULL,
        created_at TEXT DEFAULT CURRENT_TIMESTAMP
      )
    ''');
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_highlights_ref ON highlights(type, ref_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_verses_version ON bible_verses(version, book_num, chapter, verse)',
    );

    // Tier 2/3 daily-engagement tables (flashcards, journal, evening
    // examen) — purely personal data, like notes/highlights above, so
    // they must exist even on an upgrade from an older install and must
    // never be touched by _refreshContentFromAsset.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS memory_cards (
        id INTEGER PRIMARY KEY,
        book TEXT NOT NULL,
        chapter INTEGER NOT NULL,
        verse INTEGER NOT NULL,
        verse_text TEXT NOT NULL,
        reference_label TEXT NOT NULL,
        ease_factor REAL NOT NULL DEFAULT 2.5,
        interval_days INTEGER NOT NULL DEFAULT 1,
        repetitions INTEGER NOT NULL DEFAULT 0,
        due_date TEXT NOT NULL,
        created_at TEXT DEFAULT CURRENT_TIMESTAMP
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_memory_cards_due ON memory_cards(due_date)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS journal_entries (
        id INTEGER PRIMARY KEY,
        entry_date TEXT NOT NULL,
        content TEXT NOT NULL,
        created_at TEXT DEFAULT CURRENT_TIMESTAMP
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_journal_date ON journal_entries(entry_date)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS evening_examen_entries (
        id INTEGER PRIMARY KEY,
        entry_date TEXT NOT NULL UNIQUE,
        answers TEXT NOT NULL,
        created_at TEXT DEFAULT CURRENT_TIMESTAMP
      )
    ''');

    final hymnsColumns = await db.rawQuery('PRAGMA table_info(hymns)');
    final hasAudioUrl = hymnsColumns.any((c) => c['name'] == 'audio_url');
    if (!hasAudioUrl) {
      await db.execute('ALTER TABLE hymns ADD COLUMN audio_url TEXT');
    }
    // Recueil du cantique : 'CV' (Chants de Victoire) ou 'NZW' (Nyimbo za
    // Wokovu). Ajouté APRÈS audio_url, dans le même ordre que la base livrée.
    final hasHymnal = (await db.rawQuery('PRAGMA table_info(hymns)'))
        .any((c) => c['name'] == 'hymnal');
    if (!hasHymnal) {
      await db.execute('ALTER TABLE hymns ADD COLUMN hymnal TEXT');
      await db.execute("UPDATE hymns SET hymnal = 'CV' WHERE hymnal IS NULL");
    }

    Future<bool> ftsTableExists(String name) async {
      final rows = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name = ?",
        [name],
      );
      return rows.isNotEmpty;
    }

    if (!_fts5Available) return; // no FTS5 on this device: nothing to (re)build.

    if (!await ftsTableExists('bible_verses_fts')) {
      await db.execute(
        "CREATE VIRTUAL TABLE bible_verses_fts USING fts5(text, content='bible_verses', content_rowid='id', tokenize='unicode61')",
      );
      await db.execute(
        'INSERT INTO bible_verses_fts(rowid, text) SELECT id, text FROM bible_verses',
      );
    }
    if (!await ftsTableExists('hymns_fts')) {
      await db.execute(
        "CREATE VIRTUAL TABLE hymns_fts USING fts5(title, lyrics, content='hymns', content_rowid='id', tokenize='unicode61')",
      );
      await db.execute(
        'INSERT INTO hymns_fts(rowid, title, lyrics) SELECT id, title, lyrics FROM hymns',
      );
    }
    if (!await ftsTableExists('dictionary_fts')) {
      await db.execute(
        "CREATE VIRTUAL TABLE dictionary_fts USING fts5(term, definition, content='dictionary_entries', content_rowid='id', tokenize='unicode61')",
      );
      await db.execute(
        'INSERT INTO dictionary_fts(rowid, term, definition) SELECT id, term, definition FROM dictionary_entries',
      );
    }
  }

  /// Remplace le contenu de [table] par celui de la même table dans la base
  /// jointe [schema], en ne copiant que les colonnes que les deux ont : une
  /// base plus ancienne (sans la colonne `hymnal`, par exemple) ne fait pas
  /// échouer la copie. Les cantiques sans recueil sont des Chants de Victoire.
  @visibleForTesting
  static Future<void> copyTable(DatabaseExecutor txn, String table, String schema) async {
    final local = (await txn.rawQuery('PRAGMA main.table_info($table)'))
        .map((c) => c['name'] as String)
        .toList();
    final other = (await txn.rawQuery('PRAGMA $schema.table_info($table)'))
        .map((c) => c['name'] as String)
        .toSet();
    final cols = local.where(other.contains).join(', ');
    await txn.execute('DELETE FROM $table');
    await txn.execute('INSERT INTO $table($cols) SELECT $cols FROM $schema.$table');
    if (table == 'hymns') {
      await txn.execute("UPDATE hymns SET hymnal = 'CV' WHERE hymnal IS NULL");
    }
  }

  /// Refreshes Bible/hymns/dictionary content (and their search indexes)
  /// from the freshly bundled asset DB, leaving bookmarks/notes/highlights
  /// on the device completely untouched. (Mobile/desktop only.)
  static Future<void> _refreshContentFromAsset(Database db) async {
    final tempPath = await platform.getDatabasePath('app_data_asset_ref.db');
    final bytes = await _loadAssetBytes();
    await databaseFactory.writeDatabaseBytes(tempPath, bytes);

    await db.execute("ATTACH DATABASE '$tempPath' AS freshdb");
    try {
      await db.transaction((txn) async {
        if (!_fts5Available) {
          // The AFTER INSERT triggers would try to write to FTS tables
          // whose module doesn't exist here and make every INSERT fail.
          for (final t in _ftsTriggers) {
            await txn.execute('DROP TRIGGER IF EXISTS $t');
          }
        }
        for (final table in ['bible_verses', 'hymns', 'dictionary_entries']) {
          await copyTable(txn, table, 'freshdb');
        }
        if (_fts5Available) {
          await txn.execute('DELETE FROM bible_verses_fts');
          await txn.execute(
            'INSERT INTO bible_verses_fts(rowid, text) SELECT id, text FROM bible_verses',
          );
          await txn.execute('DELETE FROM hymns_fts');
          await txn.execute(
            'INSERT INTO hymns_fts(rowid, title, lyrics) SELECT id, title, lyrics FROM hymns',
          );
          await txn.execute('DELETE FROM dictionary_fts');
          await txn.execute(
            'INSERT INTO dictionary_fts(rowid, term, definition) SELECT id, term, definition FROM dictionary_entries',
          );
        }
      });
    } finally {
      await db.execute('DETACH DATABASE freshdb');
      await databaseFactory.deleteDatabase(tempPath);
    }
  }

  /// Useful during development if the bundled DB is updated and you want
  /// to force a fresh copy on next launch.
  static Future<void> resetDatabase() async {
    if (!_factoryInitialized) {
      await platform.initializeDatabaseFactory();
      _factoryInitialized = true;
    }
    final dbPath = await platform.getDatabasePath(_dbFileName);
    await databaseFactory.deleteDatabase(dbPath);
    _dbFuture = null;
  }

  /// Exposes a resolved database path/name for a scratch/temporary
  /// database, for callers outside this file (e.g. the content-update
  /// feature) that need to write downloaded bytes somewhere before
  /// merging them — kept here so they never need to import dart:io or
  /// path_provider themselves just for this.
  static Future<String> scratchDatabasePath(String fileName) async {
    if (!_factoryInitialized) {
      await platform.initializeDatabaseFactory();
      _factoryInitialized = true;
    }
    return platform.getDatabasePath(fileName);
  }

  /// Merges a freshly downloaded content database (Bible/hymns/dictionary)
  /// into the live one, WITHOUT touching the user's personal data
  /// (bookmarks, notes, highlights) — those tables are never referenced
  /// here, so they survive untouched. Used by the content-update feature
  /// (mobile/desktop only — not offered on web, see ContentUpdateScreen).
  static Future<void> mergeContentUpdate(String newDbPath) async {
    final db = await database;
    await db.execute("ATTACH DATABASE '$newDbPath' AS newdb");
    try {
      await db.transaction((txn) async {
        if (!_fts5Available) {
          // The AFTER INSERT triggers would try to write to FTS tables
          // whose module doesn't exist here and make every INSERT fail.
          for (final t in _ftsTriggers) {
            await txn.execute('DROP TRIGGER IF EXISTS $t');
          }
        }
        for (final table in ['bible_verses', 'hymns', 'dictionary_entries']) {
          await copyTable(txn, table, 'newdb');
        }
        if (_fts5Available) {
          await txn.execute('DELETE FROM bible_verses_fts');
          await txn.execute(
            'INSERT INTO bible_verses_fts(rowid, text) SELECT id, text FROM bible_verses',
          );
          await txn.execute('DELETE FROM hymns_fts');
          await txn.execute(
            'INSERT INTO hymns_fts(rowid, title, lyrics) SELECT id, title, lyrics FROM hymns',
          );
          await txn.execute('DELETE FROM dictionary_fts');
          await txn.execute(
            'INSERT INTO dictionary_fts(rowid, term, definition) SELECT id, term, definition FROM dictionary_entries',
          );
        }
      });
    } finally {
      await db.execute('DETACH DATABASE newdb');
    }
  }
}
