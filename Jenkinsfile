// Build Golden images -> push to Nexus -> deploy to the local server over SSH.
// Jenkins credentials needed:
//   nexus-docker   (username/password)  Nexus user with push rights
//   deploy-ssh     (SSH private key)    key for DEPLOY_USER on DEPLOY_HOST
pipeline {
  agent any
  options { disableConcurrentBuilds(); timeout(time: 60, unit: 'MINUTES') }
  environment {
    REGISTRY    = 'nexus.local:8082'          // Nexus Docker connector host:port
    DEPLOY_HOST = '192.168.1.10'              // local server
    DEPLOY_USER = 'deploy'
    DEPLOY_DIR  = '/opt/golden'               // repo checkout + .env on the server
    COMPOSE     = 'docker compose -f docker-compose.local.yml -f docker-compose.nexus.yml'
  }
  stages {
    stage('Build') {
      steps {
        script { env.IMAGE_VERSION = sh(returnStdout: true, script: 'git rev-parse --short=10 HEAD').trim(); env.APP_COMMIT = env.IMAGE_VERSION }
        sh 'DOCKER_BUILDKIT=1 $COMPOSE build'
      }
    }
    stage('Push to Nexus') {
      steps {
        withCredentials([usernamePassword(credentialsId: 'nexus-docker', usernameVariable: 'U', passwordVariable: 'P')]) {
          sh '''
            echo "$P" | docker login "$REGISTRY" -u "$U" --password-stdin
            $COMPOSE push
            # also move :latest
            for i in app nms web freeradius; do
              docker tag "$REGISTRY/golden/$i:$IMAGE_VERSION" "$REGISTRY/golden/$i:latest"
              docker push "$REGISTRY/golden/$i:latest"
            done
          '''
        }
      }
    }
    stage('Deploy') {
      when { branch 'main' }
      steps {
        sshagent(['deploy-ssh']) {
          sh '''
            scp -o StrictHostKeyChecking=accept-new docker-compose.local.yml docker-compose.nexus.yml deploy/ci/deploy.sh \
                $DEPLOY_USER@$DEPLOY_HOST:$DEPLOY_DIR/
            ssh $DEPLOY_USER@$DEPLOY_HOST "cd $DEPLOY_DIR && REGISTRY=$REGISTRY IMAGE_VERSION=$IMAGE_VERSION bash deploy.sh"
          '''
        }
      }
    }
  }
  post { always { sh 'docker logout $REGISTRY || true' } }
}
