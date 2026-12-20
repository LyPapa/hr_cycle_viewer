# hrm_tester

A pulzusmérés és az edzés utáni pulzus-visszaállás követésére szolgáló Flutter alkalmazás.

## Mit jelent a tau?

A **tau (τ)** a pulzus lecsengésének időállandója, másodpercben. Azt fejezi ki, milyen gyorsan csökken a pulzus a terhelési csúcs után a kiinduló pulzus felé. Kisebb tau gyorsabb, nagyobb tau lassabb lecsengést jelent.

A program a mérés első három pulzusmintájának átlagát veszi kiinduló pulzusnak (`HR0`). A csúcs után a simított pulzusgörbére exponenciális lecsengést illeszt:

```text
HR(t) - HR0 ≈ A · e^(-(t - tPeak) / τ)
```

Itt `HR(t) - HR0` a pulzus többlete a kiinduló érték fölött, `tPeak` a pulzuscsúcs ideje, `A` pedig a csúcsnál mért többlet. A számítás a logaritmikus görbére illesztett egyenes meredekségéből becsüli a tau értékét.

### Hogyan értelmezd?

Egy tau idő elteltével a modell szerint a pulzustöbblet körülbelül 37%-a marad meg, vagyis körülbelül 63%-a csökken le. Ezért a tau **nem** azt jelenti, hogy ennyi idő alatt áll vissza teljesen a pulzus.

Például 30 másodperces tau esetén 30 másodperc múlva a csúcshoz képesti pulzustöbblet nagyjából 37%-a marad meg. Két tau után körülbelül 14%, három tau után pedig körülbelül 5% marad.

A program alapértelmezett értékelési határai:

- legfeljebb 40 s: a tau önmagában nem ad figyelmeztetést;
- 40 s fölött: figyelmeztető jelzés;
- 70 s fölött: erősebb figyelmeztető jelzés.

Ezek az alkalmazásban használt tájékoztató küszöbök, nem diagnosztikai határok. A tau egy illesztett modell paramétere; rövid vagy zajos mérésnél bizonytalan lehet. Ha nincs elég használható adatpont a görbe illesztéséhez, a program nem ad tau-értéket.

## Tau és visszaállási idő

A tau a lecsengés sebességét jellemzi. A `T_rec` ezzel szemben azt méri, hány másodperc telik el a terhelés végétől addig, amíg a pulzus a program által megadott tűrésen belül visszaér a kiinduló értékhez. A két érték ezért nem azonos.
## A képernyőn látható mérőszámok

| Jelölés | Mit jelent? |
| --- | --- |
| **HR0** | Kiinduló pulzus: a mérés első három pulzusmintájának átlaga, bpm-ben. |
| **csúcs** | A mérés során elért legmagasabb, simított pulzus, bpm-ben. |
| **dHR** | A csúcs és a HR0 különbsége: `csúcs − HR0`. A zárójeles százalék `dHR / HR0 × 100`, vagyis a pulzusemelkedés aránya a kiinduló pulzushoz képest. |
| **f60** | A pulzustöbblet mekkora része csökkent az első 60 másodpercben: `(csúcs − HR(tRef + 60)) / dHR × 100`. A `tRef` a terhelés vége; ha ez nincs megadva, a pulzuscsúcs ideje. Például 82% azt jelenti, hogy a csúcshoz képesti emelkedés 82%-a lecsengett. |
| **tau** | A csúcs utáni exponenciális lecsengés becsült időállandója másodpercben. Részletes magyarázat fentebb található. |
| **T_rec** | Visszaállási idő: a terhelés végétől (ha nincs jelölve, a pulzuscsúcstól) az első olyan mintáig eltelt idő, amikor a simított pulzus visszaér a HR0 közelébe. A program „közelnek” a `max(3 bpm, dHR 10%-a)` tűrést veszi. Ha a minta nem éri el ezt, az érték hiányzik. |
| **pihenő/terhelés** | `T_rec / terhelés időtartama`, dimenzió nélküli arány. A `0,9` azt jelenti, hogy a visszaállás a terhelés idejének 0,9-szereséig tartott. |
| **terhelés** | A mérés kezdetétől a terhelés végének jelöléséig eltelt idő, másodpercben. |
| **vagus** | A rögzítéshez használt, terhelés utáni vagus ablak hossza. Alapértelmezésben 60 másodperc; a program legalább ennek leteltéig figyeli a visszaállást. |
| **restTime** | A terhelés végétől a mérés tényleges befejezéséig eltelt pihenőidő, másodpercben. Nem azonos a `T_rec` értékével. |
| **min/max** | A teljes rögzített mérés legalacsonyabb és legmagasabb nyers pulzusmintája, bpm-ben. |

## A piros, sárga és zöld értékelés

A szín az elvégzett sorozat pulzusgörbéjéből számított javaslatot foglalja össze. A küszöbök az alkalmazás beállításai, tájékoztató jellegűek.

### Piros — csökkentendő

Piros jelzés keletkezik, ha a pulzus nem állt vissza a mérés végéig, vagy az alábbi erős figyelmeztetések valamelyike fennáll:

- `f60 < 50%`;
- `tau > 70 s`;
- `T_rec / terhelés > 5`.

Egyetlen piros feltételnél, ha a pulzus visszaállt, a javaslat **−15%**. Legalább két piros feltételnél, illetve ha nincs visszaállás, a javaslat **−25%**.

### Sárga — tartható

Sárga jelzésnél az ismétlésszám változtatási javaslata **0%**. Ez figyelmeztetés vagy kevés adat esetén jelenik meg. Figyelmeztető tartományok:

- `50% ≤ f60 < 70%`;
- `40 s < tau ≤ 70 s`;
- `3 < T_rec / terhelés ≤ 5`;
- a terhelés utolsó harmadában a pulzus még a teljes `dHR` több mint 25%-ával emelkedik.

A program zöld vagy piros döntéshez legalább egy használható `f60` vagy `tau` értéket igényel. Ha ilyen adat nincs, és piros feltétel sem áll fenn, a javaslat sárga: **tartsd az ismétlésszámot, és gyűjts hosszabb mérést**.

### Zöld — növelhető

Zöld jelzéshez nem lehet piros vagy sárga feltétel, és kell legalább egy használható `f60` vagy `tau` érték. A javaslat:

- **+20%**, ha a pulzusemelkedés a kiinduló pulzus kevesebb mint 15%-a (`dHR / HR0 < 0,15`);
- egyébként **+10%**.

Külön eset: ha a pulzuscsúcs kevesebb mint 6 bpm-mel magasabb a HR0-nál, a terhelést a program túl könnyűnek tekinti, és **zöld, +25%** javaslatot ad.

## A százalékos javaslat átváltása ismétlésszámra

A következő sorozat javasolt ismétlésszáma az utolsó tényleges sorozat ismétlésszámából indul:

```text
következő ismétlés = kerekítés(utolsó ismétlés × (1 + változás százaléka / 100))
```

Az eredmény legalább egy ismétléssel változik, ha a százalékos kerekítés egyébként ugyanazt a számot adná. Ezután a program korlátozza az értéket a célismétlés felére (de legalább 3-ra) és másfélszeresére (felfelé kerekítve).

Példa 20 tényleges ismétlésnél: sárga `0%` → 20; zöld `+10%` → 22; zöld `+20%` → 24; piros `−15%` → 17; erős piros `−25%` → 15.

Két egymást követő piros sorozat után a program hosszabb pihenőt vagy a gyakorlat befejezését javasolja.
