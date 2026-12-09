<?php
/*
 * E-mails automáticos do CRM (sequências por etapa) – Drilex Automação
 * Este script roda no servidor da Drilex e envia com o remetente da Drilex.
 * Ele só busca na fila do CRM quais e-mails estão na hora e devolve o resultado.
 *
 * Instalação (cPanel):
 *   1. Envie este arquivo para public_html/crm-email.php
 *   2. Cron Jobs → a cada 15 minutos:  php -q /home/USUARIO/public_html/crm-email.php
 *   3. O link "não quero mais receber" do rodapé aponta para https://drilex.com.br/crm-email.php?sair=...
 */

// ---------- configuração
const CRM_URL        = 'https://fhgmqphszubwucvytoum.supabase.co/functions/v1/crm-email';
const CRM_TOKEN      = 'COLE_O_TOKEN_DO_CLIENTE';
const REMETENTE      = 'vendas@drilex.com.br';         // precisa ser uma conta de e-mail deste domínio
const REMETENTE_NOME = 'Drilex Automação';
const SITE           = 'https://drilex.com.br';
const RODAPE         = "Drilex Automação · drilex.com.br · (11) 97233-9716";
const COR            = '#23426B';
const LIMITE_POR_RODADA = 30;                            // evita estourar o limite de envio por hora da hospedagem

function crm(array $corpo) {
  $dados = json_encode($corpo);
  $cab = "Content-Type: application/json\r\nx-crm-token: " . CRM_TOKEN . "\r\n";
  if (function_exists('curl_init')) {
    $c = curl_init(CRM_URL);
    curl_setopt_array($c, [CURLOPT_POST => true, CURLOPT_POSTFIELDS => $dados, CURLOPT_RETURNTRANSFER => true, CURLOPT_TIMEOUT => 20,
      CURLOPT_HTTPHEADER => ['Content-Type: application/json', 'x-crm-token: ' . CRM_TOKEN]]);
    $r = curl_exec($c); curl_close($c);
  } else {
    $r = @file_get_contents(CRM_URL, false, stream_context_create(['http' => ['method' => 'POST', 'header' => $cab, 'content' => $dados, 'timeout' => 20]]));
  }
  return $r ? json_decode($r, true) : null;
}

function cab_utf8($t) { return '=?UTF-8?B?' . base64_encode($t) . '?='; }

// ---------- descadastro (visitante clicou no link do rodapé)
if (php_sapi_name() !== 'cli') {
  header('Content-Type: text/html; charset=utf-8');
  header('X-Robots-Tag: noindex');
  $chave = isset($_GET['sair']) ? preg_replace('/[^0-9a-f]/', '', $_GET['sair']) : '';
  $ok = false;
  if (strlen($chave) === 32 && ($_SERVER['REQUEST_METHOD'] === 'POST')) { $r = crm(['acao' => 'sair', 'chave' => $chave]); $ok = $r && !empty($r['ok']); }
  $titulo = $ok ? 'Pronto, você não receberá mais nossos e-mails automáticos.' : 'Não quer mais receber nossos e-mails?';
  echo '<!doctype html><html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Drilex Automação</title>'
    . '<style>body{font-family:Arial,sans-serif;background:#F2F4F7;color:#1B2733;display:grid;place-items:center;min-height:100vh;margin:0}main{background:#fff;padding:32px;border-radius:12px;max-width:440px;text-align:center;border-top:5px solid ' . COR . '}button,a.b{background:' . COR . ';color:#fff;border:0;border-radius:8px;padding:12px 20px;font-size:15px;cursor:pointer;text-decoration:none;display:inline-block}</style></head><body><main>'
    . '<img src="' . SITE . '/assets/logo-drilex.png" alt="Drilex" style="height:44px"><h1 style="font-size:20px">' . $titulo . '</h1>';
  if ($ok) echo '<p>Se precisar, fale com a gente quando quiser.</p><a class="b" href="' . SITE . '">Voltar ao site</a>';
  elseif (strlen($chave) === 32) echo '<form method="post"><p>Confirme abaixo e paramos de enviar.</p><button type="submit">Não quero mais receber</button></form>';
  else echo '<p>Link inválido.</p>';
  echo '</main></body></html>';
  exit;
}

// ---------- rodada do cron
$r = crm(['acao' => 'pendentes', 'limite' => LIMITE_POR_RODADA]);
if (!$r || empty($r['ok'])) { fwrite(STDERR, "CRM indisponível\n"); exit(1); }
$resultado = [];
foreach ($r['emails'] as $e) {
  $para = filter_var($e['para'], FILTER_VALIDATE_EMAIL);
  if (!$para) { $resultado[] = ['id' => $e['id'], 'ok' => false, 'erro' => 'E-mail inválido']; continue; }
  $sair = SITE . '/crm-email.php?sair=' . $e['chave'];
  $fronteira = 'b' . bin2hex(random_bytes(8));
  $texto = $e['texto'] . "\n\n--\n" . RODAPE . "\nNão quer mais receber? " . $sair;
  $html = '<!doctype html><html><body style="margin:0;background:#F2F4F7"><div style="max-width:600px;margin:0 auto;background:#fff;font-family:Arial,sans-serif;font-size:15px;line-height:1.6;color:#1B2733">'
    . '<div style="padding:18px 24px;border-bottom:4px solid ' . COR . '"><img src="' . SITE . '/assets/logo-drilex.png" alt="Drilex" height="36" style="display:block"></div>'
    . '<div style="padding:24px">' . $e['html'] . '</div>'
    . '<div style="padding:16px 24px;border-top:1px solid #E3E8EE;font-size:12px;color:#6B7785">' . htmlspecialchars(RODAPE)
    . '<br><a href="' . $sair . '" style="color:#6B7785">Não quero mais receber estes e-mails</a></div></div></body></html>';
  $cab = [
    'From: ' . cab_utf8(REMETENTE_NOME) . ' <' . REMETENTE . '>',
    'Reply-To: ' . ($e['responder_para'] && filter_var($e['responder_para'], FILTER_VALIDATE_EMAIL) ? $e['responder_para'] : REMETENTE),
    'MIME-Version: 1.0',
    'Content-Type: multipart/alternative; boundary="' . $fronteira . '"',
    'List-Unsubscribe: <' . $sair . '>',
  ];
  $msg = "--$fronteira\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n" . chunk_split(base64_encode($texto))
       . "--$fronteira\r\nContent-Type: text/html; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n" . chunk_split(base64_encode($html))
       . "--$fronteira--";
  $ok = @mail($para, cab_utf8($e['assunto']), $msg, implode("\r\n", $cab), '-f' . REMETENTE);
  $resultado[] = ['id' => $e['id'], 'ok' => (bool)$ok, 'erro' => $ok ? null : 'mail() recusou o envio'];
  usleep(300000);
}
if ($resultado) crm(['acao' => 'resultado', 'itens' => $resultado]);
echo count($resultado) . " e-mail(s) processado(s)\n";
