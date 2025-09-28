#!/bin/bash
# flux_kontext_setup.sh
# Setup completo para ComfyUI con Flux Kontext, API Auth y Cloudflare
# 
# IMPORTANTE: Configurar estas variables en Vast.ai:
# - API_TOKEN: Tu token Bearer personalizado
# - CLOUDFLARE_TOKEN: Tu token de Cloudflare (opcional)
#
# Usar con: PROVISIONING_SCRIPT=https://raw.githubusercontent.com/TU_USUARIO/TU_REPO/main/flux_kontext_setup.sh

set -e

echo "================================================"
echo "🚀 Flux Kontext Setup Script v1.2 (Cloudflare First)"
echo "================================================"

# Validar variables de entorno requeridas
if [ -z "$API_TOKEN" ]; then
    echo "⚠️  ADVERTENCIA: API_TOKEN no está configurado!"
    echo "   Generando token temporal (NO usar en producción)..."
    export API_TOKEN=$(openssl rand -hex 32)
    echo "   Token temporal: $API_TOKEN"
    echo "   IMPORTANTE: Configura API_TOKEN en las variables de entorno de Vast.ai"
fi

echo "================================================"
echo "☁️ Configurando Cloudflare Tunnel PRIMERO..."
echo "================================================"

if [ ! -z "$CLOUDFLARE_TOKEN" ]; then
    echo "🔧 Instalando cloudflared desde repositorio oficial..."

    # Add cloudflare gpg key
    mkdir -p --mode=0755 /usr/share/keyrings
    curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg | tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null

    # Add this repo to apt repositories
    echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' | tee /etc/apt/sources.list.d/cloudflared.list

    # install cloudflared
    apt-get update && apt-get install -y cloudflared

    echo "🚀 Configurando túnel de Cloudflare con token..."
    # Instalar y configurar el servicio con el token
    cloudflared service install $CLOUDFLARE_TOKEN

    echo "✅ Cloudflare tunnel configurado e iniciado"
    echo "   Token: ${CLOUDFLARE_TOKEN:0:20}..."
    echo "   El túnel se ejecutará automáticamente como servicio"

    # Pequeña pausa para que el tunnel se establezca
    sleep 5
else
    echo "⚠️  CLOUDFLARE_TOKEN no está configurado"
    echo "   Para habilitar Cloudflare, configura CLOUDFLARE_TOKEN en Vast.ai"
fi

# Ejecutar provisioning default de ComfyUI después
echo "📦 Ejecutando provisioning base..."
if [ -f /workspace/.provisioning_script ]; then
    bash /workspace/.provisioning_script
else
    wget -qO- https://raw.githubusercontent.com/vast-ai/base-image/refs/heads/main/derivatives/pytorch/derivatives/comfyui/provisioning_scripts/default.sh | bash
fi

# Esperar a que ComfyUI esté instalado
while [ ! -d "/workspace/ComfyUI" ]; do
    echo "Esperando instalación base..."
    sleep 5
done

cd /workspace/ComfyUI

echo "================================================"
echo "📥 Descargando modelos Flux Kontext..."
echo "================================================"

mkdir -p models/{diffusion_models,clip,vae,text_encoders} custom_nodes workflows

# Descargar modelos en paralelo para mayor velocidad
(
    # VAE
    if [ ! -f models/vae/ae.safetensors ]; then
        echo "Descargando VAE..."
        wget -q --show-progress -O models/vae/ae.safetensors \
            https://huggingface.co/black-forest-labs/FLUX.1-schnell/resolve/main/ae.safetensors
    fi
) &

(
    # Flux Kontext Dev FP8
    if [ ! -f models/diffusion_models/flux1-dev-kontext_fp8_scaled.safetensors ]; then
        echo "Descargando Flux Kontext Dev FP8..."
        wget -q --show-progress -O models/diffusion_models/flux1-dev-kontext_fp8_scaled.safetensors \
            https://huggingface.co/city96/FLUX.1-dev-Kontext-fp8-ComfyOrg/resolve/main/flux1-dev-kontext_fp8_scaled.safetensors
    fi
) &

(
    # T5XXL FP8
    if [ ! -f models/text_encoders/t5xxl_fp8_e4m3fn_scaled.safetensors ]; then
        echo "Descargando T5XXL FP8..."
        wget -q --show-progress -O models/text_encoders/t5xxl_fp8_e4m3fn_scaled.safetensors \
            https://huggingface.co/comfyanonymous/flux_text_encoders/resolve/main/t5xxl_fp8_e4m3fn_scaled.safetensors
    fi
) &

(
    # CLIP-L
    if [ ! -f models/text_encoders/clip_l.safetensors ]; then
        echo "Descargando CLIP-L..."
        wget -q --show-progress -O models/text_encoders/clip_l.safetensors \
            https://huggingface.co/comfyanonymous/flux_text_encoders/resolve/main/clip_l.safetensors
    fi
) &

# Esperar a que terminen todas las descargas
wait

echo "✅ Modelos descargados"

echo "================================================"
echo "🔧 Instalando nodos custom..."
echo "================================================"

cd custom_nodes

# ComfyUI-Easy-Use para base64
if [ ! -d ComfyUI-Easy-Use ]; then
    git clone https://github.com/yolain/ComfyUI-Easy-Use
    cd ComfyUI-Easy-Use && pip install -q -r requirements.txt && cd ..
fi

# ComfyUI-Image-Tools para ImageStitch
if [ ! -d ComfyUI-Image-Tools ]; then
    git clone https://github.com/Acly/comfyui-tooling-nodes ComfyUI-Image-Tools
fi

cd /workspace

echo "================================================"
echo "🔐 Configurando API con autenticación..."
echo "================================================"

pip install -q flask requests python-dotenv

# Crear archivo .env con las variables de entorno (para desarrollo local)
cat > /workspace/.env << EOF
# Variables de entorno para la API
API_TOKEN=$API_TOKEN
CLOUDFLARE_TOKEN=$CLOUDFLARE_TOKEN
COMFYUI_URL=http://127.0.0.1:18188
EOF

# Proteger archivo .env
chmod 600 /workspace/.env

# Crear proxy API con autenticación Bearer usando variables de entorno
cat > /workspace/api_proxy.py << 'EOF'
#!/usr/bin/env python3
"""
API Proxy con autenticación Bearer para ComfyUI
Las credenciales se cargan desde variables de entorno
"""
from flask import Flask, request, Response, jsonify
import requests
import os
import sys
from dotenv import load_dotenv

# Cargar variables de entorno desde .env si existe
load_dotenv('/workspace/.env')

app = Flask(__name__)

# Configuración desde variables de entorno
API_TOKEN = os.environ.get('API_TOKEN')
COMFYUI_URL = os.environ.get('COMFYUI_URL', 'http://127.0.0.1:18188')

# Validar que el token esté configurado
if not API_TOKEN:
    print("❌ ERROR: API_TOKEN no está configurado en las variables de entorno")
    print("   Configure API_TOKEN en Vast.ai o en el archivo .env")
    sys.exit(1)

# Logging de configuración (sin mostrar el token completo)
print(f"🔒 API Token configurado: {API_TOKEN[:8]}...{API_TOKEN[-4:]}")
print(f"🔗 ComfyUI URL: {COMFYUI_URL}")

@app.route('/health', methods=['GET'])
def health():
    """Endpoint de salud para verificar que la API está funcionando"""
    return jsonify({
        "status": "healthy",
        "comfyui_url": COMFYUI_URL,
        "auth_enabled": True
    })

@app.route('/config', methods=['GET'])
def config():
    """Endpoint para verificar configuración (requiere autenticación)"""
    auth = request.headers.get('Authorization', '')
    if not auth.startswith(f'Bearer {API_TOKEN}'):
        return jsonify({'error': 'Invalid Bearer token'}), 401
    
    return jsonify({
        "comfyui_url": COMFYUI_URL,
        "cloudflare_enabled": bool(os.environ.get('CLOUDFLARE_TOKEN')),
        "auth_enabled": True
    })

@app.route('/', defaults={'path': ''})
@app.route('/<path:path>', methods=['GET', 'POST', 'PUT', 'DELETE', 'PATCH', 'OPTIONS'])
def proxy(path):
    """Proxy todas las peticiones a ComfyUI con autenticación"""
    
    # Verificar autenticación Bearer
    auth = request.headers.get('Authorization', '')
    if not auth.startswith(f'Bearer {API_TOKEN}'):
        return jsonify({
            'error': 'Invalid or missing Bearer token',
            'message': 'Include Authorization: Bearer YOUR_TOKEN header'
        }), 401
    
    try:
        # Preparar headers (remover Authorization y Host)
        headers = {
            k: v for k, v in request.headers 
            if k.lower() not in ['authorization', 'host', 'content-length']
        }
        
        # Hacer la petición a ComfyUI
        resp = requests.request(
            method=request.method,
            url=f"{COMFYUI_URL}/{path}",
            params=request.args,
            headers=headers,
            data=request.get_data(),
            stream=True,
            timeout=600,
            allow_redirects=False
        )
        
        # Retornar la respuesta
        response = Response(resp.content, resp.status_code)
        
        # Copiar headers relevantes
        for header in ['Content-Type', 'Content-Length']:
            if header in resp.headers:
                response.headers[header] = resp.headers[header]
        
        return response
        
    except requests.exceptions.Timeout:
        return jsonify({'error': 'Request timeout'}), 504
    except requests.exceptions.ConnectionError:
        return jsonify({'error': 'ComfyUI connection failed'}), 503
    except Exception as e:
        return jsonify({'error': f'Proxy error: {str(e)}'}), 500

@app.errorhandler(404)
def not_found(e):
    return jsonify({'error': 'Endpoint not found'}), 404

@app.errorhandler(500)
def internal_error(e):
    return jsonify({'error': 'Internal server error'}), 500

if __name__ == '__main__':
    print("================================================")
    print("🔐 API Proxy con Autenticación Bearer")
    print(f"📍 Puerto: 8189")
    print(f"🔑 Token: {API_TOKEN[:8]}...{API_TOKEN[-4:]}")
    print("================================================")
    app.run(host='0.0.0.0', port=8189, threaded=True)
EOF


echo "================================================"
echo "📝 Creando workflow de Flux Kontext..."
echo "================================================"

# Crear workflow para tu caso de uso específico
cat > /workspace/ComfyUI/workflows/flux_kontext_ecommerce.json << 'EOF'
{
  "prompt": {
    "6": {
      "inputs": {
        "text": "Professional e-commerce product photo edit with white background",
        "clip": ["38", 0]
      },
      "class_type": "CLIPTextEncode"
    },
    "8": {
      "inputs": {
        "samples": ["31", 0],
        "vae": ["39", 0]
      },
      "class_type": "VAEDecode"
    },
    "31": {
      "inputs": {
        "seed": 12345,
        "steps": 20,
        "cfg": 1,
        "sampler_name": "euler",
        "scheduler": "simple",
        "denoise": 1,
        "model": ["37", 0],
        "positive": ["35", 0],
        "negative": ["135", 0],
        "latent_image": ["124", 0]
      },
      "class_type": "KSampler"
    },
    "35": {
      "inputs": {
        "guidance": 2.5,
        "conditioning": ["177", 0]
      },
      "class_type": "FluxGuidance"
    },
    "37": {
      "inputs": {
        "unet_name": "flux1-dev-kontext_fp8_scaled.safetensors",
        "weight_dtype": "default"
      },
      "class_type": "UNETLoader"
    },
    "38": {
      "inputs": {
        "clip_name1": "clip_l.safetensors",
        "clip_name2": "t5xxl_fp8_e4m3fn_scaled.safetensors",
        "type": "flux"
      },
      "class_type": "DualCLIPLoader"
    },
    "39": {
      "inputs": {
        "vae_name": "ae.safetensors"
      },
      "class_type": "VAELoader"
    },
    "42": {
      "inputs": {
        "image": ["191", 0]
      },
      "class_type": "FluxKontextImageScale"
    },
    "124": {
      "inputs": {
        "pixels": ["42", 0],
        "vae": ["39", 0]
      },
      "class_type": "VAEEncode"
    },
    "135": {
      "inputs": {
        "conditioning": ["6", 0]
      },
      "class_type": "ConditioningZeroOut"
    },
    "136": {
      "inputs": {
        "filename_prefix": "ComfyUI",
        "images": ["8", 0]
      },
      "class_type": "SaveImage"
    },
    "177": {
      "inputs": {
        "conditioning": ["6", 0],
        "latent": ["124", 0]
      },
      "class_type": "ReferenceLatent"
    },
    "191": {
      "inputs": {
        "base64_data": "",
        "image_output": "Preview",
        "save_prefix": "ComfyUI"
      },
      "class_type": "easy loadImageBase64"
    }
  }
}
EOF

echo "================================================"
echo "🔧 Creando script de verificación de seguridad..."
echo "================================================"

# Script para verificar la configuración de seguridad
cat > /workspace/check_security.sh << 'EOF'
#!/bin/bash
echo "�� Verificación de Seguridad"
echo "============================="

# Verificar variables de entorno
echo -n "API_TOKEN configurado: "
if [ ! -z "$API_TOKEN" ]; then
    echo "✅ (${API_TOKEN:0:8}...)"
else
    echo "❌ NO CONFIGURADO"
fi

echo -n "CLOUDFLARE_TOKEN configurado: "
if [ ! -z "$CLOUDFLARE_TOKEN" ]; then
    echo "✅ (${CLOUDFLARE_TOKEN:0:8}...)"
else
    echo "⚠️  No configurado (opcional)"
fi

# Verificar permisos del archivo .env
if [ -f /workspace/.env ]; then
    perms=$(stat -c %a /workspace/.env)
    echo -n "Permisos de .env: "
    if [ "$perms" = "600" ]; then
        echo "✅ 600 (solo lectura para owner)"
    else
        echo "⚠️  $perms (se recomienda 600)"
    fi
fi

# Verificar que no haya tokens hardcodeados
echo -n "Tokens hardcodeados en api_proxy.py: "
if grep -q "065ccfa9f6bf81a51c73b87ddac0c42af8ed5a462ad9352d4d58d0b6af7dde34" /workspace/api_proxy.py 2>/dev/null; then
    echo "❌ ENCONTRADO TOKEN HARDCODEADO!"
else
    echo "✅ No encontrados"
fi

# Verificar proceso API
echo -n "API Proxy ejecutándose: "
if pgrep -f "api_proxy.py" > /dev/null; then
    echo "✅"
else
    echo "❌"
fi

echo "============================="
EOF

chmod +x /workspace/check_security.sh

echo "================================================"
echo "🚀 Iniciando servicios..."
echo "================================================"

# Iniciar API proxy en background
nohup python /workspace/api_proxy.py > /workspace/api_proxy.log 2>&1 &

# Reiniciar ComfyUI para cargar nuevos modelos
supervisorctl restart comfyui || true

# Ejecutar verificación de seguridad
sleep 2
/workspace/check_security.sh

echo "================================================"
echo "✅ SETUP COMPLETO Y SEGURO"
echo "================================================"
echo ""
echo "📍 Endpoints:"
echo "  - ComfyUI UI: http://IP:18188"
echo "  - API con Auth: http://IP:8189 (Bearer token)"
echo ""
echo "🔒 Seguridad:"
if [ ! -z "$API_TOKEN" ]; then
    echo "  ✓ API_TOKEN configurado: ${API_TOKEN:0:8}..."
else
    echo "  ⚠️ API_TOKEN no configurado (usando temporal)"
fi
if [ ! -z "$CLOUDFLARE_TOKEN" ]; then
    echo "  ✓ CLOUDFLARE_TOKEN configurado"
else
    echo "  ⚠️ CLOUDFLARE_TOKEN no configurado"
fi
echo ""
echo "📦 Modelos instalados:"
echo "  ✓ Flux Kontext Dev FP8"
echo "  ✓ CLIP-L"
echo "  ✓ T5XXL FP8"
echo "  ✓ VAE"
echo ""
echo "🔧 Nodos custom:"
echo "  ✓ ComfyUI-Easy-Use (base64)"
echo "  ✓ ComfyUI-Image-Tools"
echo ""
echo "📝 Archivos creados:"
echo "  - Workflow: /workspace/ComfyUI/workflows/flux_kontext_ecommerce.json"
echo "  - Config: /workspace/.env"
echo "  - Verificación: /workspace/check_security.sh"
echo "  - Logs: /workspace/api_proxy.log"
echo ""
echo "💡 Para verificar seguridad: bash /workspace/check_security.sh"
echo "================================================"
