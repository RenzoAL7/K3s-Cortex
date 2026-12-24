# Gemma para la entrevista de GrowPath

Corre Gemma 4 E4B con llama.cpp, solo con CPU y solo dentro del clúster. Comenta el primer
intento de cada respuesta. Es opcional: sin el modelo, la entrevista usa sus guías escritas.

- **Pesos:** el pod los baja una vez de Hugging Face (5,2 GB, Apache 2.0), comprueba su
  SHA-256 y los guarda en un volumen. No pasan por el repositorio ni por la imagen. Si al
  terminar quedaría libre menos del 25 % del disco, no los baja.
- **Memoria:** unos 3 GiB fijos y hasta 3 GiB de caché del archivo, que el sistema puede
  liberar. Su request es bajo a propósito: si falta memoria, sale antes que las demás.
- **Acceso:** solo la API de GrowPath, por NetworkPolicy. No tiene Ingress.
- **Privacidad:** no guarda las respuestas ni las escribe en los registros.

## Memoria y disco

La VM tiene 4 núcleos y 22,4 GiB, con 6,7 GiB en uso el 24 de diciembre de 2026. Alcanza
para el modelo (6 GiB) junto al pipeline de Peru Spend Tracker con su overlay `2ocpu`
(5 GiB). Con el overlay `4ocpu`, que le da 12 GiB, los dos a la vez no entran.

## Medir

El modelo arranca **sin conectar a la API**: primero hay que saber cuánto tarda en la VM.
`medicion.json` es una petición real de la entrevista, con una respuesta inventada.

```bash
ssh OCI_VM 'sudo /usr/local/bin/k3s kubectl -n gpath rollout status deploy/interview-model --timeout=30m'
ssh OCI_VM 'sudo /usr/local/bin/k3s kubectl -n gpath exec -i deploy/interview-model -c llama -- curl -s -m 180 -H "content-type: application/json" -d @- http://127.0.0.1:8091/v1/chat/completions' \
  < apps/gpath/interview-model/medicion.json \
  | python3 -c 'import json,sys; t=json.load(sys.stdin)["timings"]; print(round((t["prompt_ms"]+t["predicted_ms"])/1000), "segundos")'
```

La primera medida es la que vale: al repetirla, el modelo ya tiene leída la pregunta. La API
corta a los 50 segundos y las respuestas largas tardan más, así que conviene conectarlo
solo si baja de unos 35.

## Conectar

En `apps/gpath/overlays/growth/kustomization.yaml`, dentro de `patches`:

```yaml
  - target:
      kind: Deployment
      name: gpath-analyzer-api
    patch: |-
      - op: add
        path: /spec/template/spec/containers/0/env/-
        value:
          name: INTERVIEW_MODEL_URL
          value: http://interview-model:8091
      # Sin esto, el límite por persona se comparte entre todos los visitantes: la API ve
      # la dirección de Traefik y no la suya.
      - op: add
        path: /spec/template/spec/containers/0/env/-
        value:
          name: CLIENT_IP_HEADER
          value: cf-connecting-ip
```

Comprobar que `https://growpath.renzoaguilar.dev/api/interview` responda
`{"comments":true}`.

## Retirar

Quitar primero ese parche y luego `gpath-interview-model-application.yaml` de
`clusters/rnz-prod`. Argo CD borra el pod y el volumen con los pesos.
