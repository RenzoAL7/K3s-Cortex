# Tu primera VM con Kubernetes: Growth Path

## Qué hay y qué falta

Actualización: https://gpath.tech se sirve con `apps/gpath/overlays/growth` mediante
Argo CD. Consulta `gitops-activo.md` para el estado actual y `acceso-publico.md` para
la configuración del LB, Traefik y firewall. Las notas de acceso privado de esta guía
siguen siendo útiles para diagnóstico; no aplicar `growth-demo` ni `public-demo` sobre
la aplicación gestionada por Argo CD.

- `infra/oci-vm/`: receta de instalación inicial de k3s y Argo CD.
- `apps/gpath/overlays/growth-demo/`: demo manual con imágenes ARM importadas.
- `apps/gpath/overlays/growth/`: destino de las promociones GitOps por digest.
- `clusters/rnz-prod/gpath-application.yaml`: Application de Argo CD, que lee `growth`.
- El Load Balancer y TLS público ya permiten acceder a la demo. La recolección
  Greenhouse, bucket y backups son etapas posteriores. La demo NO consulta ofertas
  reales.

No necesitas clonar Cortex dentro de la VM. Editamos la copia del Mac, publicamos los
cambios revisados y Argo CD lee GitHub. Para la instalación inicial se copiaron solo
las recetas a `/home/opc/cortex-setup`.

## Las piezas, sin asumir conocimientos

| Pieza | Para qué sirve aquí |
|---|---|
| Nodo | Tu VM; aporta CPU, memoria y disco. |
| k3s | La distribución pequeña de Kubernetes. Incluye el control-plane. |
| API server | Recibe órdenes y cambios declarados mediante `kubectl`. |
| Scheduler y controladores | Eligen dónde ejecutar los pods y mantienen el estado deseado. |
| Kubelet y containerd | Ejecutan y supervisan los contenedores en el nodo. No instalamos Docker en la VM. |
| Pod | La unidad que Kubernetes ejecuta: aquí uno para web y otro para API. |
| Deployment | Indica qué imagen y cuántas copias deben estar funcionando. |
| Service | Nombre y dirección estables para encontrar los pods aunque se reemplacen. |
| Ingress / Traefik | Dirige `/` hacia la web y `/api` hacia la API. |
| Namespace | Agrupa recursos: `gpath`, `argocd`, `kube-system`. |
| Argo CD | Compara los manifiestos en Git con el clúster y los reconcilia. |

La aplicación no usa base relacional. Kubernetes sí necesita su propio almacenamiento
de estado interno; eso es independiente de los datos de Growth Path.

## Primer ejercicio: observar, sin cambiar nada

Dentro de la VM (`ssh OCI_VM`):

```bash
sudo /usr/local/bin/k3s kubectl get nodes
sudo /usr/local/bin/k3s kubectl get pods -A
sudo /usr/local/bin/k3s kubectl -n gpath get deployments,services,ingress
sudo /usr/local/bin/k3s kubectl -n gpath logs deployment/gpath-analyzer-api --tail=20
sudo /usr/local/bin/k3s kubectl top nodes
```

Busca `Ready` en el nodo y `Running` / `1/1` en los pods. Los jobs de instalación
pueden aparecer `Completed`: terminaron su trabajo, no es un fallo.

### kubectl sin sudo

El usuario `opc` también puede usar `kubectl` directo. Se configuró así:

```bash
sudo install -m 600 -o opc -g opc /etc/rancher/k3s/k3s.yaml ~/.kube/config
touch ~/.kube/k3s-cli.yaml
echo 'export K3S_CONFIG_FILE=$HOME/.kube/k3s-cli.yaml' >> ~/.bashrc
```

`/usr/local/bin/kubectl` es el binario `k3s`. Sin `K3S_CONFIG_FILE` intenta leer la
config del servidor en `/etc/rancher/k3s`, que solo puede leer root, y en cada llamada
avisa `open /etc/rancher/k3s/config.yaml.d: permission denied`. Con una config vacía
deja de hacerlo. Las credenciales salen de `~/.kube/config`.

`~/.kube/config` es una copia: su certificado de cliente vence el 6 de septiembre de
2027. K3s renueva sus certificados al reiniciarse en los meses previos y reescribe
`k3s.yaml`, pero la copia no se actualiza. Si `kubectl` da `certificate has expired`,
volver a ejecutar la primera línea.

## Acceder sin abrir puertos públicos

En una terminal del Mac, mantener abierta:

```bash
ssh -L 18080:127.0.0.1:18080 OCI_VM \
  'sudo /usr/local/bin/k3s kubectl -n kube-system port-forward --address 127.0.0.1 service/traefik 18080:80'
```

En otra terminal del Mac, comprobar el Ingress de la demo:

```bash
curl http://localhost:18080/api/release
```

Abre `http://localhost:18080` para ver la demo que corre en la VM. El overlay demo
usa el host `localhost` para este túnel; la producción conserva `gpath.tech`.

Para Argo CD: la cuenta local `admin` está desactivada (`admin.enabled: "false"` en
`infra/argocd/argocd-cm.yaml`) y no hay SSO, así que no hay contraseña. El estado se
consulta con `kubectl -n argocd get applications`. Para ver la interfaz, `argocd admin
dashboard` se autentica con el kubeconfig de la VM. Requiere la CLI `argocd` en la VM,
con la misma versión que el servidor (v3.5.2):

```bash
ssh -L 18081:127.0.0.1:18081 OCI_VM 'argocd admin dashboard -n argocd --port 18081'
```

Interfaz: `http://localhost:18081`. La sesión Bastion expira; si el túnel no conecta,
ejecuta `bastion-start OCI_VM`. No pegues token de k3s ni kubeconfig en el repo o el chat.

## Cómo se activó GitOps

Los pasos 1 a 6 ya se completaron y se conservan como referencia. El paso 7 no consta
como ensayado. El estado actual está en `gitops-activo.md`.

1. Publicar primero un PR en Cortex con `api`, `growth` y las políticas necesarias.
2. Publicar un PR en GPath con la aplicación, sus pruebas y la CI actualizada.
3. Fusionar GPath: CI construye web y API para ARM64 y abre un PR en Cortex con digests.
4. Revisar y fusionar esa promoción. No hay merge automático de producción.
5. Revisar las aplicaciones incluidas en `clusters/rnz-prod` antes de aplicar
   `bootstrap/root-application.yaml`.
6. Argo CD debe indicar `Synced` y `Healthy`; luego probar `/api/release` por el Ingress.
7. Revertir una promoción y comprobar la recuperación con el digest anterior.

No usar `latest` ni hacer `kubectl set image` como sustituto de una promoción GitOps.
El namespace es `gpath`; los Deployments se llaman `gpath-web` y
`gpath-analyzer-api`, y los Services `gpath` y `gpath-api`. La Application se llama
`gpath-prod`. Los paquetes GHCR existentes conservan sus direcciones históricas;
el nombre de una imagen no tiene que coincidir con el de un recurso Kubernetes.

## Operación y límites

La instalación conserva SELinux `Enforcing`, el firewall y kubeconfig modo 0600.
Traefik y Argo CD tienen Services privados. Los logs de contenedores se limitan a
3 archivos de 10 MiB por contenedor. La VM trae swap: no se modifica su configuración
global; el kubelet permite arrancar y los pods mantienen la política NoSwap por defecto.

Una sola VM NO ofrece alta disponibilidad. El bucket de datos no sustituye un backup
del estado de k3s y su token. Pendiente: backup privado y prueba de restauración.

Referencias: [k3s](https://docs.k3s.io/installation/configuration),
[Argo CD](https://argo-cd.readthedocs.io/en/stable/getting_started/).
