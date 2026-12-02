#!/usr/bin/env python3
# Ajoute la tete MTP d'un GGUF Bonsai (corps PQ2_0) a un GGUF au corps PTQ1_0 : memes poids ternaires, rangement plus
# serre. Le fichier produit garde tous les tenseurs du fichier PTQ1_0 et y ajoute les tenseurs que seul le fichier
# MTP contient (le bloc MTP, place apres le dernier bloc du modele). Les metadonnees viennent du fichier MTP (nombre de
# blocs, nextn_predict_layers, liste des poids transformes par Hadamard), sauf les champs general.* du fichier PTQ1_0.
#
# Avant d'ecrire quoi que ce soit, le script verifie que les deux fichiers decrivent le meme modele :
#   - tout tenseur present dans les deux fichiers avec le meme type a les memes octets (table des mots, normes...) ;
#   - les tenseurs de types differents sont les poids ternaires (PQ2_0 d'un cote, PTQ1_0 de l'autre), de meme forme ;
#   - les metadonnees ne different que la ou le bloc MTP l'explique.
# Au moindre autre ecart, il s'arrete sans rien ecrire.
#
# Utilisation : python scripts\merge-mtp.py --base <PTQ1_0.gguf> --mtp <PQ2_0-MTP.gguf> --out <sortie.gguf> [--check-only]
from __future__ import annotations

import argparse
import hashlib
import os
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# gguf-py du fork : le seul a connaitre les types PQ2_0 (142) et PTQ1_0 (143).
for cand in (os.path.join(ROOT, 'vendor', 'llama.cpp', 'gguf-py'), os.environ.get('BONSAI_GGUF_PY', '')):
    if cand and os.path.isdir(cand):
        sys.path.insert(0, cand)
        break
import gguf  # noqa: E402

TERNARY = {'PQ2_0', 'PTQ1_0'}
# Cles dont la valeur peut differer parce que le fichier MTP compte un bloc de plus.
MTP_KEYS_SUFFIX = ('.block_count', '.nextn_predict_layers')
HADAMARD_NAMES = 'prism.hadamard.weight_names'


def fields(reader: gguf.GGUFReader) -> dict:
    out = {}
    for f in reader.fields.values():
        if f.name.startswith('GGUF.'):
            continue
        out[f.name] = f
    return out


def value(f):
    v = f.contents()
    return list(v) if isinstance(v, (list, tuple)) else v


def digest(t) -> str:
    h = hashlib.sha256()
    mv = memoryview(t.data.reshape(-1).view('uint8'))
    step = 64 << 20
    for i in range(0, len(mv), step):
        h.update(mv[i:i + step])
    return h.hexdigest()


def check(base: gguf.GGUFReader, mtp: gguf.GGUFReader) -> tuple[list[str], list]:
    errors: list[str] = []
    fb, fm = fields(base), fields(mtp)
    arch = value(fb['general.architecture'])
    if value(fm['general.architecture']) != arch:
        errors.append(f"architectures differentes : {arch} / {value(fm['general.architecture'])}")

    n_extra = value(fm.get(f'{arch}.nextn_predict_layers')) if f'{arch}.nextn_predict_layers' in fm else 0
    n_base = value(fb[f'{arch}.block_count'])
    print(f'Blocs : fichier PTQ1_0 {n_base}, fichier MTP {value(fm[f"{arch}.block_count"])} dont {n_extra} bloc(s) MTP')
    if not n_extra:
        errors.append('le fichier MTP ne declare aucun bloc MTP (nextn_predict_layers)')

    # Metadonnees
    for k in sorted(set(fb) | set(fm)):
        if k.startswith('general.'):
            continue
        if k not in fm:
            print(f'  cle seulement dans le fichier PTQ1_0 (gardee) : {k}')
            continue
        if k not in fb:
            print(f'  cle seulement dans le fichier MTP (gardee) : {k}')
            continue
        vb, vm = value(fb[k]), value(fm[k])
        if vb == vm:
            continue
        if k.endswith(MTP_KEYS_SUFFIX):
            continue
        if k == HADAMARD_NAMES and set(vb) <= set(vm):
            extra = sorted(set(vm) - set(vb))
            print(f'  {k} : {len(extra)} poids MTP en plus, ex. {extra[:3]}')
            continue
        if isinstance(vb, list) and isinstance(vm, list) and len(vm) > len(vb) and vm[:len(vb)] == vb:
            print(f'  {k} : tableau par bloc prolonge pour le bloc MTP ({len(vb)} -> {len(vm)})')
            continue
        errors.append(f'metadonnee differente : {k} = {str(vb)[:80]} / {str(vm)[:80]}')

    # Tenseurs
    tb = {t.name: t for t in base.tensors}
    tm = {t.name: t for t in mtp.tensors}
    missing = sorted(set(tb) - set(tm))
    if missing:
        errors.append(f'{len(missing)} tenseurs du fichier PTQ1_0 absents du fichier MTP, ex. {missing[:3]}')
    extra = [tm[n] for n in tm if n not in tb]
    bad_extra = [t.name for t in extra if not t.name.startswith(tuple(f'blk.{n_base + i}.' for i in range(max(1, n_extra))))]
    if bad_extra:
        errors.append(f'tenseurs propres au fichier MTP hors du bloc MTP : {bad_extra[:5]}')
    print(f'Tenseurs : {len(tb)} communs, {len(extra)} propres au bloc MTP '
          f'({sum(int(t.n_bytes) for t in extra) / 2**20:.0f} Mio)')

    n_same = n_tern = 0
    differs: set[str] = set()
    t0 = time.time()
    for name, t in tb.items():
        u = tm.get(name)
        if u is None:
            continue
        if list(t.shape) != list(u.shape):
            errors.append(f'forme differente : {name} {list(t.shape)} / {list(u.shape)}')
            continue
        ta, ua = t.tensor_type.name, u.tensor_type.name
        if ta == ua:
            if t.n_bytes != u.n_bytes or digest(t) != digest(u):
                errors.append(f'contenu different : {name} ({ta})')
                differs.add(name)
            n_same += 1
        elif ta in TERNARY and ua in TERNARY:
            n_tern += 1
        else:
            errors.append(f'types differents hors poids ternaires : {name} {ta} / {ua}')
    print(f'Verification : {n_same} tenseurs identiques octet pour octet, {n_tern} poids ternaires reemballes '
          f'({time.time() - t0:.0f} s)')
    for name in ('token_embd.weight', 'output.weight', 'output_norm.weight'):
        if name in tb:
            u = tm.get(name)
            if u is not None and u.tensor_type == tb[name].tensor_type and name not in differs:
                state = 'identique dans les deux fichiers'
            elif u is not None and {u.tensor_type.name, tb[name].tensor_type.name} <= TERNARY:
                state = f'memes poids ternaires, ranges en {u.tensor_type.name} dans le fichier MTP'
            else:
                state = 'DIFFERENT'
            print(f'  {name} : {tb[name].tensor_type.name}, {state}')
    return errors, extra


def write(base: gguf.GGUFReader, mtp: gguf.GGUFReader, extra: list, out: str) -> None:
    fb, fm = fields(base), fields(mtp)
    arch = value(fb['general.architecture'])
    writer = gguf.GGUFWriter(out, arch=arch, endianess=base.endianess)
    # Metadonnees du fichier MTP (il decrit le bloc MTP), general.* et cles propres du fichier PTQ1_0.
    for k in list(fm) + [k for k in fb if k not in fm]:
        if k == 'general.architecture':
            continue
        f = fb[k] if (k.startswith('general.') and k in fb) or k not in fm else fm[k]
        vt = f.types[0]
        sub = f.types[-1] if vt == gguf.GGUFValueType.ARRAY else None
        writer.add_key_value(k, f.contents(), vt, sub_type=sub)
    tensors = list(base.tensors) + extra
    for t in tensors:
        writer.add_tensor_info(t.name, t.data.shape, t.data.dtype, t.data.nbytes, t.tensor_type)
    writer.write_header_to_file()
    writer.write_kv_data_to_file()
    writer.write_ti_data_to_file()
    total = sum(int(t.n_bytes) for t in tensors)
    done, last = 0, 0.0
    for t in tensors:
        writer.write_tensor_data(t.data, tensor_endianess=base.endianess)
        done += int(t.n_bytes)
        if time.time() - last > 5:
            print(f'  ecrit {done / 2**30:.2f} / {total / 2**30:.2f} Gio')
            last = time.time()
    writer.close()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--base', required=True, help='GGUF au corps PTQ1_0, sans tete MTP')
    ap.add_argument('--mtp', required=True, help='GGUF avec tete MTP (corps PQ2_0)')
    ap.add_argument('--out', required=True)
    ap.add_argument('--check-only', action='store_true')
    a = ap.parse_args()
    if os.path.abspath(a.out) in (os.path.abspath(a.base), os.path.abspath(a.mtp)):
        print('La sortie doit etre un nouveau fichier.')
        return 2
    base = gguf.GGUFReader(a.base, 'r')
    mtp = gguf.GGUFReader(a.mtp, 'r')
    errors, extra = check(base, mtp)
    if errors:
        print('ARRET, fichiers incompatibles :')
        for e in errors:
            print('  - ' + e)
        return 1
    print('Fichiers compatibles.')
    if a.check_only:
        return 0
    if os.path.exists(a.out):
        print(f'{a.out} existe deja : supprime-le d abord.')
        return 2
    write(base, mtp, extra, a.out)
    print(f'Ecrit : {a.out} ({os.path.getsize(a.out) / 2**30:.2f} Gio)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
