"""JLCPCB parts-library lookup: python3 kgen/jlc.py MPN [MPN ...]   (prints LCSC code, library type, stock, price)."""
import json, sys, urllib.request
URL = "https://jlcpcb.com/api/overseas-pcb-order/v1/shoppingCart/smtGood/selectSmtComponentList"

def search(keyword, n=8):
    payload = json.dumps({"keyword": keyword, "currentPage": 1, "pageSize": 25, "searchSource": "search"}).encode()
    req = urllib.request.Request(URL, data=payload, method="POST",
                                 headers={"Content-Type": "application/json", "User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=60) as rsp:
        data = json.load(rsp)
    items = (((data.get("data") or {}).get("componentPageInfo") or {}).get("list")) or []
    out = []
    for it in items:
        prices = it.get("componentPrices") or []
        price = prices[0].get("productPrice") if prices else None
        out.append({"mpn": it.get("componentModelEn"), "lcsc": it.get("componentCode"), "type": it.get("componentLibraryType"),
                    "stock": it.get("stockCount") or 0, "price": price, "package": it.get("componentSpecificationEn"),
                    "brand": it.get("componentBrandEn")})
    return out

def best(mpn):
    key = mpn.upper().replace("-", "").replace("/", "").replace(" ", "")
    res = search(mpn)
    exact = [r for r in res if (r["mpn"] or "").upper().replace("-", "").replace("/", "").replace(" ", "").startswith(key[:max(6, len(key) - 3)])]
    pool = exact or res
    pool.sort(key=lambda r: -r["stock"])
    return pool[0] if pool else None, res

if __name__ == "__main__":
    for m in sys.argv[1:]:
        try:
            b, res = best(m)
        except Exception as e:
            print(f"{m:28s} ERROR {e}"); continue
        if not b:
            print(f"{m:28s} not found"); continue
        print(f"{m:28s} {b['mpn'] or '':26s} {b['lcsc'] or '':9s} {b['type'] or '':6s} stock {b['stock']:>7}  ${b['price']}  {b['package']}")
