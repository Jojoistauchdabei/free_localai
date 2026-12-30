/// What the Studio installs and runs: the supported GPUs, the pinned
/// versions, the models and the ComfyUI workflows. Pure data and parsing, so
/// all of it is testable without a GPU.
library;

const comfyVersion = '0.49.2';
const comfyCommit = '7eab59be245c66aeed421b7999020c748e44399a';
const dustCommit = 'f8e4e27d0223bf06ceb3b13ec54a0f1e89e71abe';
const uvVersion = '0.14.0';
const uvSha256 =
    '5ef099434875a9c9178db4c6d058b829f9b0619aaf9258ee38dec848acc216b9';
const comfyPython = '3.13';

/// A graphics card ComfyUI can use, with the PyTorch build that supports it.
class ComfyGpu {
  const ComfyGpu({
    required this.name,
    required this.vramBytes,
    required this.pci,
    required this.environment,
    required this.index,
    required this.packages,
  });

  final String name;
  final int vramBytes;

  /// `0000:03:00.0`
  final String pci;

  /// Pins ComfyUI to this card.
  final Map<String, String> environment;

  /// pip index and pinned packages.
  final String index;
  final List<String> packages;

  bool get isAmd => environment.containsKey('HIP_VISIBLE_DEVICES');
}

/// AMD's wheel index for a `gfx_target_version` from the kernel's KFD
/// topology (100100 = gfx1010), or null when AMD publishes none.
String? rocmFamily(int target) {
  final major = target ~/ 10000;
  final minor = target ~/ 100 % 100;
  final step = target % 100;
  return switch ((major, minor)) {
    (10, 1) => 'gfx101X-dgpu',
    (10, 3) => 'gfx103X-all',
    (11, 0) => 'gfx110X-all',
    (11, 5) when step <= 2 => 'gfx115$step',
    (12, 0) => 'gfx120X-all',
    _ => null,
  };
}

/// One KFD node. [hipIndex] counts the GPU nodes in kernel order.
ComfyGpu? amdGpu(
    String properties, int hipIndex, int Function(String pci) vram) {
  int value(String key) =>
      int.tryParse(RegExp('^$key (\\d+)\$', multiLine: true)
              .firstMatch(properties)
              ?.group(1) ??
          '') ??
      0;
  final family = rocmFamily(value('gfx_target_version'));
  if (family == null) return null;
  String hex(int v, int width) => v.toRadixString(16).padLeft(width, '0');
  final location = value('location_id');
  final pci = '${hex(value('domain'), 4)}:${hex(location >> 8 & 0xff, 2)}:'
      '${hex(location >> 3 & 0x1f, 2)}.${location & 7}';
  final target = value('gfx_target_version');
  final gfx = 'gfx${target ~/ 10000}${hex(target ~/ 100 % 100, 1)}'
      '${hex(target % 100, 1)}';
  return ComfyGpu(
    name: 'AMD Radeon ($gfx)',
    vramBytes: vram(pci),
    pci: pci,
    environment: {'HIP_VISIBLE_DEVICES': '$hipIndex'},
    index: 'https://repo.amd.com/rocm/whl/$family/',
    packages: const [
      'torch==2.10.0+rocm7.13.0',
      'torchvision==0.25.0+rocm7.13.0',
      'torchaudio==2.10.0+rocm7.13.0',
    ],
  );
}

/// Parses `nvidia-smi --query-gpu=index,name,memory.total,pci.bus_id,compute_cap
/// --format=csv,noheader,nounits`.
List<ComfyGpu> nvidiaGpus(String csv) {
  final gpus = <ComfyGpu>[];
  for (final line in csv.split('\n')) {
    final cells = line.split(',').map((c) => c.trim()).toList();
    if (cells.length != 5) continue;
    final mib = int.tryParse(cells[2]);
    final cap = double.tryParse(cells[4]);
    if (mib == null || cap == null || cap < 5.0) continue;
    // Current PyTorch dropped everything before Turing; cu126 still has it.
    final current = cap >= 7.5;
    gpus.add(ComfyGpu(
      name: 'NVIDIA ${cells[1].replaceFirst('NVIDIA ', '')}',
      vramBytes: mib << 20,
      pci: cells[3].toLowerCase(),
      environment: {
        'CUDA_DEVICE_ORDER': 'PCI_BUS_ID',
        'CUDA_VISIBLE_DEVICES': cells[0],
      },
      index: 'https://download.pytorch.org/whl/${current ? 'cu130' : 'cu126'}/',
      packages: current
          ? const [
              'torch==2.12.1+cu130',
              'torchvision==0.27.1+cu130',
              'torchaudio==2.11.0+cu130',
            ]
          : const [
              'torch==2.10.0+cu126',
              'torchvision==0.25.0+cu126',
              'torchaudio==2.10.0+cu126',
            ],
    ));
  }
  return gpus;
}

class ComfyFile {
  const ComfyFile(this.path, this.url, this.bytes, this.sha256);

  /// Below the models folder, for example `vae/flux2-vae.safetensors`.
  final String path;
  final String url;
  final int bytes;
  final String sha256;

  String get name => path.split('/').last;
}

enum StudioModel {
  flux(
    title: 'FLUX.2 klein 4B',
    label: 'Fast image',
    summary: 'Quick pictures in 4 steps.',
    license: 'Apache 2.0',
    ramGb: 16,
    files: [
      ComfyFile(
          'diffusion_models/flux-2-klein-4b-fp8.safetensors',
          'https://huggingface.co/black-forest-labs/FLUX.2-klein-4b-fp8/resolve/main/flux-2-klein-4b-fp8.safetensors',
          4070624520,
          '97ed34fe0567e436200f2faee3939b88f2b5d99f8af2a4dc16532c4245c0ccb6'),
      ComfyFile(
          'text_encoders/qwen_3_4b.safetensors',
          'https://huggingface.co/Comfy-Org/Flux-2-Klein-4B/resolve/main/split_files/text_encoders/qwen_3_4b.safetensors',
          8044982048,
          '6c671498573ac2f7a5501502ccce8d2b08ea6ca2f661c458e708f36b36edfc5a'),
      ComfyFile(
          'vae/flux2-vae.safetensors',
          'https://huggingface.co/Comfy-Org/Flux-2-Klein-4B/resolve/main/split_files/vae/flux2-vae.safetensors',
          336211292,
          '868fe7b343cc8f3a19dbcfcafbc3d5f888802be3f89bd81b65b3621a066ce8f3'),
    ],
  ),
  qwen(
    title: 'Qwen-Image 2.1 Turbo',
    label: 'Text in image',
    summary: 'Slower, but writes readable text into pictures.',
    license: 'Qwen Research, check the terms before commercial use',
    ramGb: 32,
    files: [
      ComfyFile(
          'diffusion_models/qwen_image_2.1_turbo_int8_convrot.safetensors',
          'https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/diffusion_models/qwen_image_2.1_turbo_int8_convrot.safetensors',
          7256787829,
          '8144a0182964aa8403ad6dbc011db837304167d235161b9aabaa8532e967314c'),
      ComfyFile(
          'text_encoders/qwen3vl_8b_int8_convrot.safetensors',
          'https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/text_encoders/qwen3vl_8b_int8_convrot.safetensors',
          9350798360,
          '8bfd0f6e12abf2d2d697ecc888e5e90b0d6741d6708f05799f53afa560452e8f'),
      ComfyFile(
          'vae/qwen_image_2.1_vae_bf16.safetensors',
          'https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/vae/qwen_image_2.1_vae_bf16.safetensors',
          675509688,
          'bb21f7473051e1ac368515dd3f2e15cd44d7a11748ee8823e1ddca3e4876b7c9'),
    ],
  ),
  dust(
    title: 'Dust 2B',
    label: '3D object',
    summary: 'Turns a photo or a sentence into a 3D model (GLB).',
    license: 'CC BY-NC 4.0, non-commercial use only',
    ramGb: 16,
    files: [
      ComfyFile(
          'text_encoders/dust-research-v1-2b_bf16.safetensors',
          'https://huggingface.co/Sandflow/dust-research-v1-comfyui/resolve/main/text_encoders/dust-research-v1-2b_bf16.safetensors',
          4426558864,
          '663b42703890a79636e50410a831940be39427d850ee6afee15b43d9da9df647'),
    ],
  );

  const StudioModel({
    required this.title,
    required this.label,
    required this.summary,
    required this.license,
    required this.ramGb,
    required this.files,
  });

  final String title;
  final String label;
  final String summary;
  final String license;

  /// System RAM below which the model is likely to swap.
  final int ramGb;
  final List<ComfyFile> files;

  int get bytes => files.fold(0, (sum, f) => sum + f.bytes);
  bool get makesImages => this != StudioModel.dust;
}

enum StudioShape {
  square('Square', 1024, 1024),
  portrait('Portrait', 832, 1216),
  landscape('Landscape', 1216, 832);

  const StudioShape(this.label, this.width, this.height);
  final String label;
  final int width;
  final int height;
}

/// The ComfyUI API workflow for one run. [image] is a file name in ComfyUI's
/// input folder and only used by [StudioModel.dust].
Map<String, dynamic> studioWorkflow(
  StudioModel model, {
  required String prompt,
  required int seed,
  StudioShape shape = StudioShape.square,
  String? image,
}) {
  Map<String, dynamic> node(String type, Map<String, dynamic> inputs) =>
      {'class_type': type, 'inputs': inputs};

  if (model == StudioModel.dust) {
    return {
      'clip': node('CLIPLoader', {
        'clip_name': model.files.single.name,
        'type': 'stable_diffusion',
        'device': 'default',
      }),
      if (image != null) ...{
        'photo': node('LoadImage', {'image': image}),
        'views': node('DustViews', {
          'image_1': ['photo', 0],
          'mask_1': ['photo', 1],
          'preserve_resolution': false,
        }),
      },
      'program': node(image == null ? 'DustGenerateText' : 'DustGenerate', {
        'clip': ['clip', 0],
        'form': 'parts',
        'joints': false,
        'max_tokens': 32768,
        'temperature': 0.0,
        'seed': seed,
        'largest_dimension': 0,
        if (image == null) 'text': prompt,
        if (image != null) ...{
          'order_seed': '0',
          'views': ['views', 0],
        },
      }),
      'mesh': node('DustSand3DExecute', {
        'program': ['program', 0],
        'form': 'auto',
        'joints': false,
        'export': 'materials',
        'strict_booleans': true,
        'timeout_s': 240,
        'memory_mb': 6144,
        'fail_on_error': true,
      }),
      'save': node('SaveGLB', {
        'mesh': ['mesh', 0],
        'filename_prefix': 'studio_3d',
      }),
    };
  }

  final flux = model == StudioModel.flux;
  final size = {'width': shape.width, 'height': shape.height};
  return {
    'model': node('UNETLoader', {
      'unet_name': model.files[0].name,
      'weight_dtype': 'default',
    }),
    'clip': node('CLIPLoader', {
      'clip_name': model.files[1].name,
      'type': flux ? 'flux2' : 'qwen_image',
      'device': 'default',
    }),
    'vae': node('VAELoader', {'vae_name': model.files[2].name}),
    if (flux) ...{
      'positive': node('CLIPTextEncode', {
        'clip': ['clip', 0],
        'text': prompt,
      }),
      'negative': node('ConditioningZeroOut', {
        'conditioning': ['positive', 0],
      }),
      'latent': node('EmptyFlux2LatentImage', {...size, 'batch_size': 1}),
      'sigmas': node('Flux2Scheduler', {'steps': 4, ...size}),
    } else ...{
      'positive': node('TextEncodeQwenImage21', {
        'clip': ['clip', 0],
        'prompt': prompt,
        'negative_prompt': '',
        'resolution': 1024,
      }),
      'cache': node('QwenImage21Cache', {
        'model': ['model', 0],
        'device': 'auto',
        'dtype': 'default',
      }),
      'latent': node('EmptyLatentImage', {...size, 'batch_size': 1}),
      'sigmas': node('ManualSigmas', {
        'sigmas': '1.0, 0.978453, 0.95418, 0.926626, 0.89508, 0.845148, '
            '0.704534, 0.414568, 0',
      }),
    },
    'guider': node('CFGGuider', {
      'model': [flux ? 'model' : 'cache', 0],
      'positive': ['positive', 0],
      'negative': flux ? ['negative', 0] : ['positive', 1],
      'cfg': 1.0,
    }),
    'sampler': node('KSamplerSelect', {'sampler_name': 'euler'}),
    'noise': node('RandomNoise', {'noise_seed': seed}),
    'sample': node('SamplerCustomAdvanced', {
      'noise': ['noise', 0],
      'guider': ['guider', 0],
      'sampler': ['sampler', 0],
      'sigmas': ['sigmas', 0],
      'latent_image': ['latent', 0],
    }),
    'decode': node('VAEDecode', {
      'samples': ['sample', 0],
      'vae': ['vae', 0],
    }),
    'save': node('SaveImage', {
      'images': ['decode', 0],
      'filename_prefix': 'studio_${model.name}',
    }),
  };
}
