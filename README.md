# Prueba: Terraform con CodePipeline y CodeBuild

Despliega una EC2 pequeña en **una cuenta de AWS**. GitHub solo guarda el código, y lo demás ocurre en la cuenta:

- un merge a `main` arranca un pipeline de CodePipeline;
- CodeBuild calcula el plan dentro de tu VPC;
- el pipeline espera a que alguien lo apruebe en la consola de AWS;
- CodeBuild aplica exactamente ese plan.

No hay GitHub Actions ni OIDC, y la aprobación funciona con cualquier plan de GitHub, también en repos privados.

```mermaid
sequenceDiagram
  actor P as Persona
  participant G as GitHub
  participant L as CodePipeline
  participant C as CodeBuild en la VPC
  participant A as AWS
  P->>G: merge a main
  G->>L: aviso por CodeConnections
  L->>G: descarga el código
  L->>C: paso Plan, rol pipeline-plan
  C->>A: terraform plan
  C-->>L: artefacto con código y tfplan
  L-->>P: paso Approve, pendiente
  Note over P,L: hasta 7 días en espera, sin nada encendido
  alt aprueba
    P->>L: Approve
    L->>C: paso Apply, rol terraform-apply
    C->>A: terraform apply tfplan
    C-->>L: resultado
  else rechaza o no responde
    Note over L: la ejecución falla sin aplicar nada
  end
```

**Coste:** unos céntimos.

| Pieza | Precio |
|---|---|
| CodePipeline V2 | 0,002 USD por minuto de acción; los 100 primeros minutos de cada mes son gratis y la espera de aprobación no cuenta |
| CodeBuild | 0,005 USD por minuto |
| EC2 `t4g.micro` | 0,0092 USD por hora mientras exista |
| NAT | no se cuenta: la VPC ya debe tenerla |

## Qué hay en el repositorio

| Ruta | Qué es |
|---|---|
| `bootstrap/account-baseline.yaml` | lo que tiene que existir antes de Terraform: el bucket de state y el rol `terraform-apply` |
| `platform/pipeline/` | los proyectos de CodeBuild `pipeline-plan` y `terraform-apply`, y un pipeline por stack |
| `stacks/app/` | la prueba: una EC2 sin IP pública ni puertos abiertos |
| `accounts/dev.*` | los valores de la cuenta, y la lista de stacks con pipeline |

Hay dos pipelines:

- **`stacks-app`** despliega la EC2.
- **`platform-pipeline`** despliega los propios pipelines. Un administrador los crea a mano una sola vez; a partir de ahí, cualquier cambio
  en `platform/pipeline` pasa por su pipeline, con plan y aprobación como el resto.

## Requisitos

- **AWS:** credenciales de administrador en la AWS CLI v2, con la región configurada. Una VPC con al menos una **subred privada que
  salga a Internet por una NAT**. La subred tiene que ser de la propia cuenta: CodeBuild no admite VPC compartidas.
- **No puede haber otra prueba de Terraform en la misma cuenta.** Si hiciste la de GitHub con CodeBuild (runner o lanzamiento), sigue antes
  su apartado de limpieza. Las tres usan el mismo stack `terraform-baseline`, el mismo bucket de state, el mismo rol y proyecto
  `terraform-apply` y el mismo state de la EC2.
- **GitHub:** cualquier plan. Es mejor un repo privado: `accounts/dev.tfvars` lleva el ID de la cuenta y de la VPC.
- **Herramientas:** `git`, `gh` con sesión iniciada y Terraform 1.17.3. Terraform en local solo hace falta para crear los pipelines la
  primera vez y para limpiar.

En los comandos, cambia `ORG/REPO` por tu organización o usuario y el nombre del repositorio. Todos se lanzan desde la raíz del
repositorio.

## 1. Crear el repositorio en GitHub

Sin subir nada todavía:

```bash
gh repo create ORG/REPO --private --source . --remote origin
```

## 2. Crear la base en la cuenta

```bash
aws cloudformation deploy --stack-name terraform-baseline \
  --template-file bootstrap/account-baseline.yaml --capabilities CAPABILITY_NAMED_IAM
```

Crea el bucket `tfstate-<cuenta>-<región>` y el rol `terraform-apply`. Ese rol solo lo puede asumir el proyecto de CodeBuild del mismo
nombre, y no puede modificarse a sí mismo.

## 3. Conectar AWS con GitHub

```bash
CONNECTION_ARN=$(aws codeconnections create-connection --provider-type GitHub \
  --connection-name github --query ConnectionArn --output text)
```

La conexión nace en estado pendiente y hay que autorizarla en la consola:

1. Abre *Developer Tools → Settings → Connections* y elige `github`.
2. Pulsa *Update pending connection*, luego *Install a new app*, y elige el repositorio.
3. Pulsa *Connect*.

Comprueba que ha quedado lista:

```bash
aws codeconnections get-connection --connection-arn "$CONNECTION_ARN" \
  --query Connection.ConnectionStatus --output text      # AVAILABLE
```

## 4. Rellenar los valores de la cuenta

Cambia `VPC_ID` y `SUBNETS` por los tuyos. Las subredes van entre comillas y separadas por comas:

```bash
VPC_ID=vpc-0123456789abcdef0
SUBNETS='"subnet-0aaaaaaaaaaaaaaaa", "subnet-0bbbbbbbbbbbbbbbb"'
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGION=$(aws configure get region)
REPOSITORY=$(gh repo view --json nameWithOwner --jq .nameWithOwner)

sed -i \
  -e "s|__ACCOUNT_ID__|$ACCOUNT_ID|g" -e "s|__REGION__|$REGION|g" \
  -e "s|__VPC_ID__|$VPC_ID|g" -e "s|__SUBNET_IDS__|$SUBNETS|g" \
  -e "s|__REPOSITORY__|$REPOSITORY|g" -e "s|__CONNECTION_ARN__|$CONNECTION_ARN|g" \
  accounts/*

grep -rn __ accounts    # no debe salir nada
```

## 5. Subir el código

El pipeline lee el código de GitHub, así que tiene que estar allí antes de crearlo:

```bash
git add -A && git commit -m "Terraform con CodePipeline" && git push -u origin main
```

## 6. Crear los pipelines

Esto lo hace un administrador **una sola vez**, desde su máquina. Terraform enseña el plan y pide confirmación con `yes`:

```bash
terraform -chdir=platform/pipeline init -backend-config="$PWD/accounts/dev.s3.tfbackend"
terraform -chdir=platform/pipeline apply -var-file="$PWD/accounts/dev.tfvars"
```

Crea estas piezas:

- el bucket de artefactos `pipeline-<cuenta>-<región>`;
- el security group `terraform-pipeline`;
- los roles `pipeline-plan` y `codepipeline-terraform`;
- los proyectos de CodeBuild `pipeline-plan` y `terraform-apply`, con sus log groups;
- los dos pipelines.

Comprueba que están:

```bash
aws codepipeline list-pipelines --query 'pipelines[].name' --output text   # platform-pipeline  stacks-app
```

Cada pipeline arranca solo al crearse, con el último commit de `main`. Si alguno no arranca, lánzalo a mano:

```bash
aws codepipeline start-pipeline-execution --name stacks-app
```

## 7. Aprobar el despliegue de la EC2

Abre *CodePipeline → Pipelines → stacks-app*.

1. Cuando el paso *Plan* termine, pulsa *View details* y abre los logs. Abajo debe decir `Plan: 1 to add`.
2. En el paso *Approve*, pulsa *Review*, luego *Approve* y *Submit*. El paso *Apply* lanza el build `terraform-apply` con el plan que
   acabas de ver.
3. Comprueba la instancia:

   ```bash
   aws ec2 describe-instances --filters Name=tag:Name,Values=terraform-test Name=instance-state-name,Values=running \
     --query 'Reservations[].Instances[].[InstanceId,SubnetId,PrivateIpAddress]' --output text
   ```

4. Comprueba que el build corrió dentro de la VPC:

   ```bash
   BUILD=$(aws codebuild list-builds-for-project --project-name terraform-apply --query 'ids[0]' --output text)
   aws codebuild batch-get-builds --ids "$BUILD" --query 'builds[0].[buildStatus,vpcConfig.vpcId]' --output text
   ```

El pipeline `platform-pipeline` también espera en *Approve*, con `No changes` en el plan. Apruébalo o recházalo: no cambia nada.

Para ver por dónde va un pipeline sin abrir la consola:

```bash
aws codepipeline get-pipeline-state --name stacks-app \
  --query 'stageStates[].[stageName,latestExecution.status]' --output text
```

## 8. Probar un cambio

Cambia el nombre de la instancia y súbelo a `main`, directamente o mezclando un pull request:

```bash
sed -i 's/Name = "terraform-test"/Name = "terraform-test-2"/' stacks/app/main.tf
git commit -am "Renombra la EC2" && git push
```

Solo arranca `stacks-app`, porque cada pipeline mira únicamente su carpeta y `accounts/`. El plan debe decir `1 to change`. Apruébalo y
comprueba el nuevo nombre.

**Prueba también el rechazo.** Haz otro cambio, súbelo y pulsa *Reject* en *Approve*. La ejecución acaba en `Failed` y el proyecto
`terraform-apply` no tiene ningún build nuevo. El cambio sigue en `main` sin aplicar: *Release change* vuelve a calcular el plan.

## Quién puede aprobar

En la prueba apruebas tú, con permisos de administrador. En uso real, aprobar es este permiso de IAM: dáselo solo a los aprobadores, y a los
demás, acceso de lectura a CodePipeline.

```json
{
  "Effect": "Allow",
  "Action": "codepipeline:PutApprovalResult",
  "Resource": "arn:aws:codepipeline:REGION:ACCOUNT_ID:*/Approve/Approve"
}
```

El `tfplan` puede llevar secretos en claro, así que limita también quién lee el bucket de artefactos.

## Si algo falla

| Síntoma | Causa probable |
|---|---|
| El paso *Source* falla con un error de la conexión | la conexión no está `AVAILABLE`, o la app de GitHub no tiene acceso al repositorio (paso 3) |
| Un push a `main` no arranca el pipeline | el cambio no toca la carpeta del stack ni `accounts/` |
| El build falla al crear la interfaz de red, o no descarga nada | la subred no sale a Internet por una NAT, o es de una VPC compartida |
| *Plan* falla con `AccessDenied` en un `.tflock` | el bucket de `accounts/dev.s3.tfbackend` no es el de la base (paso 4) |
| *Apply* falla con `Saved plan is stale` | algo cambió el state después del plan: *Release change* |
| *Apply* falla con `AccessDenied` sobre `role/terraform-apply` | es lo esperado: el rol no puede modificarse a sí mismo |
| El botón *Review* no aparece | tu usuario no tiene `codepipeline:PutApprovalResult` |
| *Approve* falla sin que nadie lo toque | pasaron 7 días sin respuesta: no se aplicó nada |

## Limpiar

Con las credenciales de administrador y las variables de los pasos 3 y 4, destruye primero la EC2 y luego los pipelines:

```bash
for stack in stacks/app platform/pipeline; do
  terraform -chdir="$stack" init -backend-config="$PWD/accounts/dev.s3.tfbackend"
  terraform -chdir="$stack" destroy -var-file="$PWD/accounts/dev.tfvars"
done

aws codeconnections delete-connection --connection-arn "$CONNECTION_ARN"
aws cloudformation delete-stack --stack-name terraform-baseline
aws cloudformation wait stack-delete-complete --stack-name terraform-baseline
```

El bucket `tfstate-<cuenta>-<región>` se conserva a propósito para no perder el state. Para borrarlo, en la consola de S3 elígelo, pulsa
*Empty* y luego *Delete*. Si quieres, borra también el repositorio con `gh repo delete ORG/REPO`, y la app *AWS Connector for GitHub* en
*GitHub → Settings → Applications*.
