// Reader of the file infobase coordination database 1Cv8tmp.1CD (storage format 8.3.8): only reads, never writes.
// While anyone is connected to a file infobase, the platform keeps this file in the infobase folder; object locks are
// in table OBJECTLOCKS, sessions in ACTIVEUSERS. The file is open by the platform, so it is read with shared access.
//
// Layout (same as 1Cv8.1CD):
//   page 0   "1CDBMSV8", version 8.3.8.0, pages (uint32), reserved (int32), page size (uint32)
//   object   header page: 1C FD, fat level (int16), versions (3 x uint32), length (uint64), page numbers (uint32...);
//            fat level 1 -> pages of page numbers
//   page 2   root object = blob store of 256-byte blocks (next uint32, used uint16, 250 bytes); block 1 = language[32],
//            number of tables (int32), blob indexes of the table descriptions
//   record   "free" byte, 8 hidden bytes when the table has {"Recordlock","1"}, then the fields in description order;
//            a nullable field has a 1-byte flag in front. VB = uint16 length + data, NVC = uint16 chars + UTF-16,
//            N = BCD with a sign nibble (1 = plus), DT = 7 bytes BCD yyyymmddhhmmss.
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace V8OL
{
    public class TmpDbField
    {
        public string Name, Type;
        public bool Nullable;
        public int Length, Precision;
    }

    public class TmpDbTable
    {
        public string Name;
        public List<TmpDbField> Fields = new List<TmpDbField>();
        public List<long> Files = new List<long>();
        public bool RecordLock;
    }

    public class TmpDb : IDisposable
    {
        readonly FileStream fs;
        readonly int pageSize;
        public readonly Dictionary<string, TmpDbTable> Tables = new Dictionary<string, TmpDbTable>(StringComparer.OrdinalIgnoreCase);

        public TmpDb(string path)
        {
            fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            byte[] h = ReadAt(0, 24);
            if (Encoding.ASCII.GetString(h, 0, 8) != "1CDBMSV8")
                throw new InvalidDataException("not a 1CD file: " + path);
            if (h[8] != 8 || h[9] != 3 || h[10] != 8)
                throw new InvalidDataException(string.Format("1CD storage format {0}.{1}.{2} is not supported (only 8.3.8)", h[8], h[9], h[10]));
            pageSize = BitConverter.ToInt32(h, 20);
            Obj root = new Obj(this, 2);
            byte[] head = root.Blob(1);
            int n = BitConverter.ToInt32(head, 32);
            for (int i = 0; i < n; i++)
            {
                byte[] d = root.Blob(BitConverter.ToUInt32(head, 36 + 4 * i));
                string s = d.Length > 1 && d[1] == 0 ? Encoding.Unicode.GetString(d) : Encoding.UTF8.GetString(d);
                TmpDbTable t = ParseTable(s);
                if (t != null) Tables[t.Name] = t;
            }
        }

        public void Dispose() { fs.Dispose(); }

        byte[] ReadAt(long pos, int size)
        {
            byte[] b = new byte[size];
            fs.Position = pos;
            int got = 0;
            while (got < size)
            {
                int r = fs.Read(b, got, size - got);
                if (r <= 0) throw new EndOfStreamException("unexpected end of 1CD file");
                got += r;
            }
            return b;
        }

        class Obj
        {
            readonly TmpDb db;
            public readonly long Length;
            readonly List<uint> pages = new List<uint>();

            public Obj(TmpDb db, long pageNo)
            {
                this.db = db;
                int ps = db.pageSize;
                byte[] h = db.ReadAt(pageNo * ps, ps);
                if (h[0] != 0x1C || h[1] != 0xFD) throw new InvalidDataException("no data object at page " + pageNo);
                short fat = BitConverter.ToInt16(h, 2);
                Length = (long)BitConverter.ToUInt64(h, 16);
                long n = (Length + ps - 1) / ps;
                if (fat == 0)
                {
                    for (int i = 0; i < n; i++) pages.Add(BitConverter.ToUInt32(h, 24 + 4 * i));
                }
                else
                {
                    int per = ps / 4;
                    long fatPages = (n + per - 1) / per;
                    for (int i = 0; i < fatPages && pages.Count < n; i++)
                    {
                        byte[] fp = db.ReadAt((long)BitConverter.ToUInt32(h, 24 + 4 * i) * ps, ps);
                        for (int j = 0; j < per && pages.Count < n; j++) pages.Add(BitConverter.ToUInt32(fp, 4 * j));
                    }
                }
            }

            public byte[] Read(long off, int size)
            {
                int ps = db.pageSize;
                byte[] outb = new byte[size];
                int done = 0;
                while (done < size)
                {
                    int pi = (int)(off / ps), po = (int)(off % ps);
                    int take = Math.Min(size - done, ps - po);
                    byte[] part = db.ReadAt((long)pages[pi] * ps + po, take);
                    Buffer.BlockCopy(part, 0, outb, done, take);
                    off += take;
                    done += take;
                }
                return outb;
            }

            public byte[] Blob(uint index)
            {
                MemoryStream ms = new MemoryStream();
                int guard = 0;
                while (index != 0 && guard++ < 100000)
                {
                    byte[] blk = Read((long)index * 256, 256);
                    uint next = BitConverter.ToUInt32(blk, 0);
                    int len = BitConverter.ToUInt16(blk, 4);
                    ms.Write(blk, 6, Math.Min(len, 250));
                    index = next;
                }
                return ms.ToArray();
            }
        }

        // --- table descriptions: brace text {"NAME",0,{"Fields",{...}},{"Indexes",...},{"Recordlock","1"},{"Files",a,b,c}}
        static List<object> ParseBrace(string s, ref int i)
        {
            List<object> list = new List<object>();
            i++;                                                // '{'
            StringBuilder tok = new StringBuilder();
            bool haveTok = false;
            while (i < s.Length)
            {
                char ch = s[i];
                if (ch == '"')
                {
                    StringBuilder q = new StringBuilder();
                    i++;
                    while (i < s.Length)
                    {
                        if (s[i] == '"') { if (i + 1 < s.Length && s[i + 1] == '"') { q.Append('"'); i += 2; continue; } i++; break; }
                        q.Append(s[i++]);
                    }
                    tok.Append(q.ToString());
                    haveTok = true;
                }
                else if (ch == '{') { list.Add(ParseBrace(s, ref i)); haveTok = false; tok.Length = 0; continue; }
                else if (ch == ',' || ch == '}')
                {
                    if (haveTok) list.Add(tok.ToString().Trim());
                    tok.Length = 0;
                    haveTok = false;
                    i++;
                    if (ch == '}') return list;
                }
                else
                {
                    if (!char.IsWhiteSpace(ch)) { tok.Append(ch); haveTok = true; }
                    i++;
                }
            }
            return list;
        }

        static TmpDbTable ParseTable(string s)
        {
            int start = s.IndexOf('{');
            if (start < 0) return null;
            List<object> t = ParseBrace(s, ref start);
            if (t.Count == 0) return null;
            TmpDbTable tab = new TmpDbTable();
            tab.Name = t[0] as string;
            foreach (object x in t)
            {
                List<object> l = x as List<object>;
                if (l == null || l.Count == 0) continue;
                string key = l[0] as string;
                if (key == "Fields")
                {
                    for (int k = 1; k < l.Count; k++)
                    {
                        List<object> f = l[k] as List<object>;
                        if (f == null || f.Count < 5) continue;
                        TmpDbField fd = new TmpDbField();
                        fd.Name = (string)f[0];
                        fd.Type = (string)f[1];
                        fd.Nullable = (string)f[2] == "1";
                        fd.Length = int.Parse((string)f[3]);
                        fd.Precision = int.Parse((string)f[4]);
                        tab.Fields.Add(fd);
                    }
                }
                else if (key == "Files")
                {
                    for (int k = 1; k < l.Count; k++) tab.Files.Add(long.Parse((string)l[k]));
                }
                else if (key == "Recordlock")
                {
                    tab.RecordLock = l.Count > 1 && (string)l[1] == "1";
                }
            }
            return tab;
        }

        static int FieldSize(TmpDbField f)
        {
            switch (f.Type)
            {
                case "B": return f.Length;
                case "L": return 1;
                case "N": return (f.Length + 2) / 2;
                case "NC": return f.Length * 2;
                case "NVC": return f.Length * 2 + 2;
                case "VB": return f.Length + 2;
                case "RV": return 16;
                case "NT": return 8;
                case "I": return 8;
                case "DT": return 7;
            }
            throw new InvalidDataException("unknown field type " + f.Type);
        }

        static string Hex(byte[] b, int off, int len)
        {
            StringBuilder sb = new StringBuilder(len * 2);
            for (int i = 0; i < len; i++) sb.Append(b[off + i].ToString("x2"));
            return sb.ToString();
        }

        // Records of a table as dictionaries: B/VB -> byte[], NVC/NC -> string, N -> decimal, DT -> "yyyy-MM-ddTHH:mm:ss",
        // L -> bool; blob references (NT, I) and RV are skipped.
        public List<Dictionary<string, object>> Records(string table)
        {
            List<Dictionary<string, object>> result = new List<Dictionary<string, object>>();
            TmpDbTable t;
            if (!Tables.TryGetValue(table, out t)) return result;
            int reclen = 1 + (t.RecordLock ? 8 : 0);
            foreach (TmpDbField f in t.Fields) reclen += FieldSize(f) + (f.Nullable ? 1 : 0);
            Obj data = new Obj(this, t.Files[0]);
            if (data.Length == 0) return result;
            byte[] raw = data.Read(0, (int)data.Length);
            for (int i = 0; i + reclen <= raw.Length; i += reclen)
            {
                if (raw[i] != 0) continue;                       // free record
                int off = i + 1 + (t.RecordLock ? 8 : 0);
                Dictionary<string, object> rec = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
                foreach (TmpDbField f in t.Fields)
                {
                    int size = FieldSize(f);
                    if (f.Nullable)
                    {
                        bool isNull = raw[off] == 0;
                        off++;
                        if (isNull) { rec[f.Name] = null; off += size; continue; }
                    }
                    object v = null;
                    switch (f.Type)
                    {
                        case "B":
                            byte[] b = new byte[size];
                            Buffer.BlockCopy(raw, off, b, 0, size);
                            v = b;
                            break;
                        case "VB":
                            int vl = Math.Min(BitConverter.ToUInt16(raw, off), f.Length);
                            byte[] vb = new byte[vl];
                            Buffer.BlockCopy(raw, off + 2, vb, 0, vl);
                            v = vb;
                            break;
                        case "NVC":
                            int cl = Math.Min(BitConverter.ToUInt16(raw, off), f.Length);
                            v = Encoding.Unicode.GetString(raw, off + 2, cl * 2);
                            break;
                        case "NC":
                            v = Encoding.Unicode.GetString(raw, off, size).TrimEnd(' ', '\0');
                            break;
                        case "L":
                            v = raw[off] != 0;
                            break;
                        case "N":
                            string h = Hex(raw, off, size);
                            string digits = h.Substring(1, Math.Min(f.Length, h.Length - 1));
                            decimal num = digits.Length > 0 ? decimal.Parse(digits) : 0m;
                            for (int p = 0; p < f.Precision; p++) num /= 10m;
                            v = h[0] == '1' ? num : -num;
                            break;
                        case "DT":
                            string d = Hex(raw, off, 7);
                            v = string.Format("{0}-{1}-{2}T{3}:{4}:{5}", d.Substring(0, 4), d.Substring(4, 2), d.Substring(6, 2),
                                d.Substring(8, 2), d.Substring(10, 2), d.Substring(12, 2));
                            break;
                    }
                    rec[f.Name] = v;
                    off += size;
                }
                result.Add(rec);
            }
            return result;
        }

        // 16 bytes in direct order (as 1C prints a UUID) -> "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
        public static string RawUuid(byte[] b, int off)
        {
            string h = Hex(b, off, 16);
            return h.Substring(0, 8) + "-" + h.Substring(8, 4) + "-" + h.Substring(12, 4) + "-" + h.Substring(16, 4) + "-" + h.Substring(20, 12);
        }

        // 16 bytes of a Windows GUID (little-endian first three parts)
        public static string LeGuid(byte[] b) { return new Guid(b).ToString(); }
    }
}
